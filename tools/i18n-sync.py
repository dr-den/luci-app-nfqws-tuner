#!/usr/bin/env python3
"""Extract _('...') strings from htdocs JS into po/templates/nfqws-tuner.pot
and merge them into po/<lang>/nfqws-tuner.po (keeps existing translations).
For SDK users LuCI's ./build/i18n-scan.pl does the same job."""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
JS_RE = re.compile(r"""_\(\s*'((?:[^'\\]|\\.)*)'""")


def js_unescape(s):
    return re.sub(r"\\(.)", lambda m: {'n': '\n', 't': '\t'}.get(m.group(1), m.group(1)), s)


def po_escape(s):
    return s.replace('\\', '\\\\').replace('"', '\\"').replace('\n', '\\n')


def scan():
    msgs = []
    for d, _, files in os.walk(os.path.join(ROOT, 'htdocs')):
        for f in sorted(files):
            if f.endswith('.js'):
                for m in JS_RE.finditer(open(os.path.join(d, f), encoding='utf-8').read()):
                    s = js_unescape(m.group(1))
                    if s not in msgs:
                        msgs.append(s)
    return msgs


def read_po(path):
    tr = {}
    if not os.path.exists(path):
        return tr
    sys.path.insert(0, os.path.dirname(__file__))
    import po2lmo
    for ctx, msgid, plural, msgstr in po2lmo.parse_po(path):
        tr[msgid] = msgstr
    return tr


def write(path, msgs, tr=None, lang=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w', encoding='utf-8', newline='\n') as f:
        f.write('msgid ""\nmsgstr ""\n"Content-Type: text/plain; charset=UTF-8\\n"\n')
        if lang == 'ru':
            f.write('"Language: ru\\n"\n"Plural-Forms: nplurals=3; plural=(n%10==1 && n%100!=11 ? 0 : '
                    'n%10>=2 && n%10<=4 && (n%100<10 || n%100>=20) ? 1 : 2);\\n"\n')
        f.write('\n')
        for m in msgs:
            f.write('msgid "%s"\nmsgstr "%s"\n\n' % (po_escape(m), po_escape((tr or {}).get(m, ''))))


if __name__ == '__main__':
    msgs = scan()
    write(os.path.join(ROOT, 'po', 'templates', 'nfqws-tuner.pot'), msgs)
    for lang in sys.argv[1:] or ['ru']:
        p = os.path.join(ROOT, 'po', lang, 'nfqws-tuner.po')
        tr = read_po(p)
        write(p, msgs, tr, lang)
        missing = [m for m in msgs if not tr.get(m)]
        print('%s: %d strings, %d untranslated' % (lang, len(msgs), len(missing)))
        for m in missing:
            print('  -', m[:80])
