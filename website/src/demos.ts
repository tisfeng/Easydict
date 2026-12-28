export const demos = [
  {
    id: 'input', height: 664, shortcut: '⌥ + A',
    en: { label: 'Typed text', before: 'Press ', after: ', type your text, then press Return.' },
    zh: { label: '输入翻译', before: '按 ', after: '，输入文字后按回车' },
  },
  {
    id: 'mouse', height: 666,
    en: { label: 'Mouse selection', before: 'Select text and hover over the lookup icon.' },
    zh: { label: '鼠标划词', before: '选中文字，将鼠标悬停在查询图标上' },
  },
  {
    id: 'shortcut', height: 662, shortcut: '⌥ + D',
    en: { label: 'Selection shortcut', before: 'Select text and press ', after: '.' },
    zh: { label: '快捷键划词', before: '选中文字后按 ', after: '' },
  },
  {
    id: 'capture', height: 666, shortcut: '⌥ + S',
    en: { label: 'Screenshot translation', before: 'Press ', after: ' and select an area to translate.' },
    zh: { label: '截图翻译', before: '按 ', after: '，框选要翻译的区域' },
  },
  {
    id: 'silent', height: 589, shortcut: '⌥ + ⇧ + S',
    en: { label: 'Silent OCR', before: 'Press ', after: ' and select an area to copy its text to the clipboard.' },
    zh: { label: '静默截图 OCR', before: '按 ', after: '，框选区域后文字会自动复制到剪贴板' },
  },
];
