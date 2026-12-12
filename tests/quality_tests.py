#!/usr/bin/env python3
"""Code-quality guards (Grok guide): gate constants in one
place, no bare force-unwrap/fatalError, file-size report.
Run: python3 tests/quality_tests.py [root]"""
import pathlib, re, sys
root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else '.')
swift = sorted((root / 'LinovaVM').rglob('*.swift'))
errors = []
# Gate literal must live only in LaunchConstants (code, not
# comments/strings): hasPrefix("10.7.") anywhere else fails.
for p in swift:
    if p.name == 'LaunchConstants.swift':
        continue
    for i, line in enumerate(p.read_text(errors='ignore').splitlines(), 1):
        if 'hasPrefix("10.7.")' in line:
            errors.append(f'{p}:{i} gate literal, use LaunchConstants')
        code = line.split('//')[0]
        if re.search(r'\bfatalError\(', code) and 'why' not in line.lower():
            errors.append(f'{p}:{i} fatalError without why-comment')
        if re.search(r'\bas!\s', code):
            errors.append(f'{p}:{i} force cast as!')
sizes = sorted(((len(p.read_text(errors="ignore").splitlines()), p.name)
                for p in swift), reverse=True)
print('largest:', ', '.join(f'{n} {s}' for s, n in sizes[:5]))
for e in errors:
    print('ERROR', e)
print(f'quality: {len(errors)} errors, {len(swift)} swift files')
sys.exit(1 if errors else 0)
