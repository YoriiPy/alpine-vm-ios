import TipKit

/// TipKit hints: teach the non-obvious features in context,
/// once, instead of a manual nobody reads.
struct QuickMenuTip: Tip {
    var title: Text { Text("Быстрое меню") }
    var message: Text? {
        Text("Пауза, снапшот, скриншот, фокус-режим и режимы мыши — в стеклянной кнопке в углу экрана Linux.")
    }
    var image: Image? { Image(systemName: "circle.grid.2x2.fill") }
}

