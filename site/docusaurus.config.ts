import type { Config } from '@docusaurus/types';
import type * as Preset from '@docusaurus/preset-classic';
import { themes as prismThemes } from 'prism-react-renderer';

// 프로젝트 성격 고지 (guide-site G9)와 클라우드 검증 환경 종료 안내. 모든 페이지 상단에 닫을 수 없게 띄운다
const NOTICE =
  'Telos 는 개인 기술 검증을 위한 프로젝트입니다. 프로덕션 환경에서 쓰도록 만든 제품이 아니며, 보안·가용성·데이터 보존·지원을 보장하지 않습니다. <a href="/#not-this-project">자세히</a><br/>2026년 12월 클라우드 검증 환경을 내려 포털(portal.telos-srep.cloud)은 더 이상 접속할 수 없습니다. 이 사이트는 설계와 검증 기록으로 남겨 둡니다. <a href="/#cloud-env-ended">자세히</a>';

const config: Config = {
  title: 'Telos',
  tagline: '멀티 클러스터 GitOps 배포 플랫폼 가이드',
  favicon: 'img/favicon.svg',

  url: 'https://docs.telos-srep.cloud',
  baseUrl: '/',
  trailingSlash: true,

  onBrokenLinks: 'throw',
  onBrokenAnchors: 'throw',

  // 한국어만 제공한다 (guide-site G6). 다국어 가이드는 만들지 않는다
  i18n: {
    defaultLocale: 'ko',
    locales: ['ko'],
  },

  markdown: {
    mermaid: true,
    hooks: {
      onBrokenMarkdownLinks: 'throw',
    },
  },
  themes: [
    '@docusaurus/theme-mermaid',
    [
      '@easyops-cn/docusaurus-search-local',
      {
        hashed: true,
        language: ['ko', 'en'],
        indexBlog: false,
        docsRouteBasePath: '/',
        highlightSearchTermsOnTargetPage: true,
      },
    ],
  ],

  // 본문 캡처·다이어그램 클릭 시 크게보기 팝업
  clientModules: ['./src/clientModules/zoom.ts'],

  plugins: [
    // theme-mermaid 3.10.2 는 선택 패키지 @mermaid-js/layout-elk 가 없어도 클라이언트 번들에서 import 를 해석하려다 실패한다
    // (Module not found). ELK 레이아웃은 쓰지 않고, 0.1.x 는 mermaid 12 와 peer 가 맞지 않아 설치하지 않는다. 빈 모듈로 막는다
    () => ({
      name: 'telos-no-mermaid-elk',
      configureWebpack: () => ({
        resolve: { alias: { '@mermaid-js/layout-elk': false } },
      }),
    }),
  ],

  presets: [
    [
      'classic',
      {
        docs: {
          routeBasePath: '/',
          sidebarPath: './sidebars.ts',
          showLastUpdateTime: true,
        },
        blog: false,
        theme: {
          customCss: ['./src/css/telos-tokens.css', './src/css/custom.css'],
        },
      } satisfies Preset.Options,
    ],
  ],

  themeConfig: {
    // 링크 미리보기 썸네일 (og:image · twitter:image). 1200x630
    image: 'img/og-telos.png',
    announcementBar: {
      id: 'project-notice-env-ended',
      content: NOTICE,
      isCloseable: false,
    },
    colorMode: {
      defaultMode: 'light',
      respectPrefersColorScheme: true,
    },
    navbar: {
      title: 'Telos',
      logo: { alt: 'Telos', src: 'img/favicon.svg' },
      items: [
        { type: 'docSidebar', sidebarId: 'guide', position: 'left', label: '가이드' },
      ],
    },
    footer: {
      style: 'light',
      copyright: 'Telos 개인 기술 검증 프로젝트. 프로덕션 사용을 전제로 하지 않습니다.',
    },
    mermaid: {
      theme: { light: 'neutral', dark: 'dark' },
    },
    prism: {
      theme: prismThemes.github,
      darkTheme: prismThemes.dracula,
      additionalLanguages: ['bash', 'yaml', 'toml', 'kotlin', 'groovy', 'docker', 'properties', 'nginx'],
    },
  } satisfies Preset.ThemeConfig,
};

export default config;
