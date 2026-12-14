import SwiftUI
import UIKit

/// Drag editor for a custom pad skin (PPSSPP "Edit touch
/// control layout", DeltaStyles Flex move/resize). Only a
/// custom- copy is ever edited: builtins stay the reference
/// layout, so Reset is free and a bad edit cannot break the
/// stock pads. The editor is a sheet over Settings, never
/// over the live overlay, so no key can reach the guest
/// while dragging — a stuck key in a real Linux is pain.
/// Coordinates stay normalized (x/y 0...1): the JSON format
/// does not change and import/export keep working. One
/// layout serves both orientations in v1; normalized
/// positions survive rotation with the center free.
struct PadSkinEditorView: View {
    let onSave: (PadSkin) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var draft: PadSkin
    private let original: PadSkin
    @State private var selectedId: String?
    /// Undo snapshots of the whole skin (value type, ~1 KB
    /// each, capped at 32 — a few tens of KB at most).
    @State private var undoStack: [PadSkin] = []
    @State private var dragStart: (id: String, x: Double, y: Double)?
    @State private var magnetOn = false
    @State private var confirmDiscard = false

    init(skin: PadSkin, onSave: @escaping (PadSkin) -> Void) {
        self.onSave = onSave
        self.original = skin
        _draft = State(initialValue: skin)
        _selectedId = State(initialValue: skin.elements.first?.id)
    }

    private var dirty: Bool { draft != original }
    private var selectedIndex: Int? {
        draft.elements.firstIndex { $0.id == selectedId }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    canvas
                        .listRowInsets(EdgeInsets())
                    Text("Перетаскивай кнопки. Тап — выбрать. Магнит к центру и соседям, сетка 1%. Ввод в Linux в редакторе отключён.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Скин") {
                    TextField("Название", text: $draft.name)
                    HStack {
                        Text("Прозрачность")
                        Slider(value: $draft.opacity, in: 0.2...1)
                    }
                    HStack {
                        Button("Добавить кнопку") { addElement() }
                            .disabled(draft.elements.count >= 24)
                        Spacer()
                        Button("Отменить правку") { undo() }
                            .disabled(undoStack.isEmpty)
                        Button("Сброс") {
                            pushUndo()
                            draft = original
                            selectedId = draft.elements.first?.id
                        }
                        .disabled(!dirty)
                    }
                }
                if let i = selectedIndex {
                    elementSection(i)
                }
            }
            .navigationTitle("Раскладка: \(original.name)")
            .sheetChrome()
            .macOpen()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") {
                        if dirty { confirmDiscard = true }
                        else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { save() }
                        .disabled(draft.elements.isEmpty)
                }
            }
            .confirmationDialog("Сбросить правки раскладки?",
                                isPresented: $confirmDiscard,
                                titleVisibility: .visible) {
                Button("Сбросить", role: .destructive) { dismiss() }
                Button("Продолжить правку", role: .cancel) {}
            }
        }
    }

    // MARK: - Canvas

    private var canvas: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.85)
                grid(in: geo.size)
                ForEach(draft.elements) { element in
                    elementView(element, in: geo.size)
                }
            }
        }
        .frame(height: 340)
        .clipped()
    }

    private func grid(in size: CGSize) -> some View {
        Path { path in
            for step in 1..<10 {
                let x = size.width * Double(step) / 10
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                let y = size.height * Double(step) / 10
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
        }
        .stroke(Color.white.opacity(0.12), lineWidth: 1)
    }

    private func elementView(_ element: PadElement,
                             in size: CGSize) -> some View {
        let diameter = 56 * element.scale
        let selected = element.id == selectedId
        return ZStack {
            Circle().fill(Color.black.opacity(0.45))
            Text(element.label)
                .font(.headline.monospaced())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(.white)
        }
        .frame(width: diameter, height: diameter)
        .overlay(Circle().stroke(
            selected ? Color.yellow : Color.cyan.opacity(0.6),
            lineWidth: selected ? 3 : 1.5))
        .opacity(draft.opacity)
        .position(x: element.x * size.width,
                  y: element.y * size.height)
        // High priority: dragging a button must not scroll
        // the Form underneath it.
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    drag(element, value: value, in: size)
                }
                .onEnded { _ in dragStart = nil }
        )
    }

    private func drag(_ element: PadElement,
                      value: DragGesture.Value, in size: CGSize) {
        guard size.width > 0, size.height > 0,
              let i = draft.elements.firstIndex(
                where: { $0.id == element.id }) else { return }
        if dragStart?.id != element.id {
            // One undo step per drag, not per frame.
            pushUndo()
            dragStart = (element.id,
                         draft.elements[i].x, draft.elements[i].y)
            selectedId = element.id
        }
        guard let start = dragStart else { return }
        let rawX = start.x + value.translation.width / size.width
        let rawY = start.y + value.translation.height / size.height
        let others = draft.elements.filter { $0.id != element.id }
        let x = PadLayoutMath.place(
            rawX, targets: [0.5] + others.map(\.x))
        let y = PadLayoutMath.place(
            rawY, targets: [0.5] + others.map(\.y))
        let magnet = x.magnet || y.magnet
        if magnet && !magnetOn {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        magnetOn = magnet
        draft.elements[i].x = PadLayoutMath.clampX(x.value)
        draft.elements[i].y = PadLayoutMath.clampY(y.value)
    }

    // MARK: - Selected element panel

    @ViewBuilder private func elementSection(_ i: Int) -> some View {
        Section("Кнопка «\(draft.elements[i].label)»") {
            HStack {
                Text("Подпись")
                TextField("до 4 символов", text: Binding(
                    get: { draft.elements[i].label },
                    set: { draft.elements[i].label = $0 }))
                    .multilineTextAlignment(.trailing)
            }
            Picker("Режим", selection: Binding(
                get: { draft.elements[i].mode },
                set: { draft.elements[i].mode = $0 })) {
                Text("Обычная").tag(PadMode.momentary)
                Text("Hold").tag(PadMode.hold)
                Text("Turbo").tag(PadMode.turbo)
            }
            .pickerStyle(.segmented)
            if draft.elements[i].mode == .turbo {
                Stepper("Turbo: \(draft.elements[i].turboHz) Гц",
                        value: Binding(
                            get: { draft.elements[i].turboHz },
                            set: { draft.elements[i].turboHz = $0 }),
                        in: 5...30)
            }
            HStack {
                Text("Размер")
                Slider(value: Binding(
                    get: { draft.elements[i].scale },
                    set: { draft.elements[i].scale = $0 }),
                   in: 0.6...1.6)
            }
            bindingRows(i)
            HStack {
                Button("Дублировать") { duplicate(i) }
                    .disabled(draft.elements.count >= 24)
                Spacer()
                Button("Удалить", role: .destructive) { remove(i) }
                    .disabled(draft.elements.count <= 1)
            }
        }
    }

    @ViewBuilder private func bindingRows(_ i: Int) -> some View {
        ForEach(Array(draft.elements[i].bindings.enumerated()),
                id: \.offset) { offset, keysym in
            HStack {
                Text(offset == 0 ? "Клавиша" : "Комбо +")
                Spacer()
                keyMenu(current: keysym) { picked in
                    pushUndo()
                    draft.elements[i].bindings[offset] = picked
                }
                if draft.elements[i].bindings.count > 1 {
                    Button(role: .destructive) {
                        pushUndo()
                        draft.elements[i].bindings.remove(at: offset)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                }
            }
        }
        if draft.elements[i].bindings.count < 4 {
            HStack {
                Text("Добавить в комбо")
                Spacer()
                keyMenu(current: nil) { picked in
                    guard !draft.elements[i].bindings
                        .contains(picked) else { return }
                    pushUndo()
                    draft.elements[i].bindings.append(picked)
                }
            }
        }
    }

    private func keyMenu(current: UInt32?,
                         pick: @escaping (UInt32) -> Void) -> some View {
        Menu {
            ForEach(PadKeyCatalog.groups, id: \.name) { group in
                Menu(group.name) {
                    ForEach(group.keys, id: \.keysym) { key in
                        Button(key.name) { pick(key.keysym) }
                    }
                }
            }
        } label: {
            Text(current.map(PadKeyCatalog.name(of:)) ?? "Выбрать")
        }
    }

    // MARK: - Edits

    private func pushUndo() {
        undoStack.append(draft)
        if undoStack.count > 32 { undoStack.removeFirst() }
    }

    private func undo() {
        guard let previous = undoStack.popLast() else { return }
        draft = previous
        if selectedIndex == nil {
            selectedId = draft.elements.first?.id
        }
    }

    private func addElement() {
        guard draft.elements.count < 24 else { return }
        pushUndo()
        let element = PadElement(
            id: "el-\(UUID().uuidString.prefix(6).lowercased())",
            x: 0.5, y: 0.5, label: "X", bindings: [0x78])
        draft.elements.append(element)
        selectedId = element.id
    }

    private func duplicate(_ i: Int) {
        guard draft.elements.count < 24 else { return }
        pushUndo()
        var copy = draft.elements[i]
        copy.id = "el-\(UUID().uuidString.prefix(6).lowercased())"
        copy.x = PadLayoutMath.clampX(copy.x + 0.08)
        copy.y = PadLayoutMath.clampY(copy.y + 0.08)
        draft.elements.append(copy)
        selectedId = copy.id
    }

    private func remove(_ i: Int) {
        guard draft.elements.count > 1 else { return }
        pushUndo()
        draft.elements.remove(at: i)
        selectedId = draft.elements.first?.id
    }

    private func save() {
        var skin = draft
        skin.sanitize()
        // The editor must never store a skin the importer
        // would have to repair: sanitize is the same gate.
        guard skin.isValid else { return }
        onSave(skin)
        dismiss()
    }
}

/// White-listed keys for the editor picker: the same X11
/// keysyms the VNC keyboard row and builtin skins send.
/// Free-form keysym entry is deliberately absent — a typo
/// there is a dead button with no way to see why.
enum PadKeyCatalog {
    struct Key: Identifiable {
        var name: String
        var keysym: UInt32
        var id: UInt32 { keysym }
    }
    struct Group {
        var name: String
        var keys: [Key]
    }

    static let groups: [Group] = [
        Group(name: "Буквы", keys: "abcdefghijklmnopqrstuvwxyz"
            .map { Key(name: String($0).uppercased(),
                       keysym: UInt32($0.asciiValue ?? 0)) }),
        Group(name: "Цифры", keys: "0123456789"
            .map { Key(name: String($0),
                       keysym: UInt32($0.asciiValue ?? 0)) }),
        Group(name: "Стрелки и навигация", keys: [
            Key(name: "←", keysym: 0xff51),
            Key(name: "↑", keysym: 0xff52),
            Key(name: "→", keysym: 0xff53),
            Key(name: "↓", keysym: 0xff54),
            Key(name: "Home", keysym: 0xff50),
            Key(name: "End", keysym: 0xff57),
            Key(name: "PgUp", keysym: 0xff55),
            Key(name: "PgDn", keysym: 0xff56),
        ]),
        Group(name: "Служебные", keys: [
            Key(name: "Space", keysym: 0x20),
            Key(name: "Enter", keysym: 0xff0d),
            Key(name: "Esc", keysym: 0xff1b),
            Key(name: "Tab", keysym: 0xff09),
            Key(name: "Backspace", keysym: 0xff08),
            Key(name: "Del", keysym: 0xffff),
            Key(name: "Shift", keysym: 0xffe1),
            Key(name: "Ctrl", keysym: 0xffe3),
            Key(name: "Alt", keysym: 0xffe9),
        ]),
        Group(name: "F-клавиши", keys: (1...12).map {
            Key(name: "F\($0)", keysym: UInt32(0xffbe + $0 - 1))
        }),
    ]

    static func name(of keysym: UInt32) -> String {
        for group in groups {
            if let key = group.keys.first(where: {
                $0.keysym == keysym
            }) { return key.name }
        }
        return String(format: "0x%X", keysym)
    }
}
