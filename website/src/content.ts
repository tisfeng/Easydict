export const repo = 'https://github.com/tisfeng/Easydict';
export const dmg = `${repo}/releases/latest/download/Easydict.dmg`;
export const brew = 'brew install --cask easydict';

export type Locale = 'en' | 'zh';
export type Page = 'home' | 'download' | 'docs';

export function pathFor(locale: Locale, page: Page = 'home', slug = '') {
  const suffix = page === 'docs' ? '/docs' + (slug ? '/' + slug : '') : page === 'download' ? '/download' : '';
  return (locale === 'zh' ? '/zh' : '') + suffix + '/';
}

export function guideFor(locale: Locale, slug = '') {
  return pathFor(locale, 'docs', slug);
}

export const copy = {
  en: {
    language: '简体中文',
    features: 'Usage',
    guide: 'Guide',
    download: 'Download',
    skip: 'Skip to content',
    title: 'Easydict — Dictionary & translator for Mac',
    description: 'Look up words, translate screenshots, and compare translations on your Mac with Easydict. Explore dictionaries, AI explanations, and local models.',
    eyebrow: 'OPEN SOURCE · BUILT FOR MAC',
    hero: ['Translate', 'as you read.'],
    heroImage: 'Easydict on macOS showing an English sentence and its Chinese translations.',
    intro: 'A free, open-source dictionary and translator for macOS. Compare translations and AI explanations in one window.',
    heroCaption: 'Compare translations of the same sentence in one window.',
    downloadMac: 'Download for macOS',
    installWithBrew: 'Install with Homebrew',
    highlights: [
      'Automatic language detection and 52 translation languages',
      'Translate selected text by hovering over the lookup icon or pressing a shortcut',
      'Translate a screenshot or copy the recognized text straight to the clipboard',
      'Listen to text with a choice of text-to-speech services',
      'Choose from over 20 services, including system dictionaries, online translation, and local AI models',
    ],
    docs: 'Documentation',
    guideQuickLinks: ['Complete Usage Guide', 'Services Overview', 'How to use Apple Dictionary', 'How to use MDict', 'How to use Apple Translate', 'Set up Codex'],
    requirements: 'Free and open source · macOS 13 or later',
    command: 'Homebrew command',
    copy: 'Copy',
    copied: 'Copied',
    copyError: 'Select the command to copy it.',
    source: 'Source code',
    issues: 'Report an issue',
    releases: 'Release notes',
    sponsor: 'Sponsor',
    footer: 'An open source dictionary and translator for macOS.',
    downloadTitle: 'Download Easydict for Mac',
    downloadDescription: 'Install the latest stable Easydict release for macOS, with a DMG or Homebrew.',
    downloadHeading: 'Get Easydict',
    downloadIntro: 'Install the latest stable release for macOS 13 or later.',
    dmgTitle: 'Disk image',
    dmgText: 'Open the downloaded DMG, drag Easydict into Applications, then open it from there.',
    dmg: 'Download DMG',
    brewText: 'If you already use Homebrew, run this command in Terminal.',
    legacy: 'Using macOS 11 or 12?',
    legacyLink: 'Download Easydict 2.7.2',
    firstRun: 'Using Easydict for the first time',
    permissions: [
      ['Accessibility', 'Lets Easydict read and replace selected text in other apps.'],
      ['Screen Recording', 'Lets Easydict capture the area you select for screenshot translation or OCR.'],
      ['Automation', 'Allows Easydict to interact with browsers or Shortcuts when needed.'],
    ],
    privacy: 'Apple Vision recognizes text on your Mac. Online OCR may send images to the provider. Each active online translation service may receive your text. For local queries, disable online services and OCR fallback.',
    fullGuide: 'Read the full guide',
  },
  zh: {
    language: 'English',
    features: '使用方式',
    guide: '使用指南',
    download: '下载',
    skip: '跳至正文',
    title: 'Easydict — Mac 上的词典与翻译工具',
    description: 'Easydict 是一款免费开源的 Mac 词典与翻译应用，支持划词查词、截图翻译、多种译文对比、AI 讲解和本地模型。',
    eyebrow: '免费开源 · 为 MAC 打造',
    hero: ['选中文字，', '即刻翻译。'],
    heroImage: 'Easydict 的 macOS 查询窗口，显示一条英文示例及其中文翻译。',
    intro: '免费开源的 macOS 词典与翻译应用。划词或截图，在同一个窗口对比多种译文和 AI 解释。',
    heroCaption: '同一句话，多种译文放在一起看。',
    downloadMac: '下载 macOS 版',
    installWithBrew: '用 Homebrew 安装',
    highlights: [
      '开箱即用，自动识别输入语言，支持 52 种可选翻译语言',
      '选中文字后，悬停在查询图标上或按快捷键即可翻译',
      '截图翻译，或用静默 OCR 将文字直接复制到剪贴板',
      '支持多种语音朗读服务',
      '支持 20 多种服务，包括系统词典、在线翻译和本地 AI 模型',
    ],
    docs: '文档',
    guideQuickLinks: ['完整使用指南', '服务总览', '如何使用 macOS 系统词典', '如何使用 MDict', '如何使用 macOS 系统翻译', '配置 Codex'],
    requirements: '免费开源 · macOS 13 或更高版本',
    command: 'Homebrew 安装命令',
    copy: '复制',
    copied: '已复制',
    copyError: '请选中命令手动复制。',
    source: '源代码',
    issues: '问题反馈',
    releases: '更新日志',
    sponsor: '赞助',
    footer: '为 macOS 打造的开源词典与翻译工具。',
    downloadTitle: '下载 Easydict for Mac',
    downloadDescription: '通过 DMG 或 Homebrew 安装最新版 Easydict，适用于 macOS。',
    downloadHeading: '下载 Easydict',
    downloadIntro: '安装最新稳定版，适用于 macOS 13 或更高版本。',
    dmgTitle: 'DMG 安装包',
    dmgText: '打开下载的 DMG，把 Easydict 拖入「应用程序」文件夹，再从那里打开。',
    dmg: '下载 DMG',
    brewText: '如果你已经安装 Homebrew，在终端运行这条命令即可。',
    legacy: '还在使用 macOS 11 或 12？',
    legacyLink: '下载 Easydict 2.7.2',
    firstRun: '首次使用 Easydict',
    permissions: [
      ['辅助功能', '允许 Easydict 读取和替换你在其他应用中选中的文字。'],
      ['屏幕录制', '允许 Easydict 截取你选择的区域，以便翻译或识别其中的文字。'],
      ['自动化', '在需要时允许 Easydict 与浏览器或快捷指令交互。'],
    ],
    privacy: 'Apple Vision 在本机识别文字。在线 OCR 可能将图片发送给服务商，同时启用的在线翻译服务也可能分别收到查询文本。如需仅在本机处理，请停用在线服务和在线 OCR 回退。',
    fullGuide: '阅读完整使用指南',
  },
} as const;
