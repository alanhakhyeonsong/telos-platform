import type { SidebarsConfig } from '@docusaurus/plugin-content-docs';

// 목차 계획은 site/README.md "목차" 에 있다. 쓴 페이지만 사이드바에 넣는다
const sidebars: SidebarsConfig = {
  guide: [
    'intro',
    {
      type: 'category',
      label: '아키텍처',
      link: { type: 'doc', id: 'architecture/index' },
      items: [
        'architecture/clusters',
        'architecture/components',
        'architecture/networking',
        'architecture/observability',
        'architecture/delivery-flow',
        'architecture/access-model',
      ],
    },
    {
      type: 'category',
      label: '앱 배포하기',
      link: { type: 'doc', id: 'pipeline/index' },
      items: ['pipeline/onboarding', 'pipeline/build-files', 'pipeline/toolchains'],
    },
  ],
};

export default sidebars;
