import type { SidebarsConfig } from '@docusaurus/plugin-content-docs';

// 목차 계획은 site/README.md "목차" 에 있다. 쓴 페이지만 사이드바에 넣는다
const sidebars: SidebarsConfig = {
  guide: [
    'intro',
    'getting-started',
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
    {
      type: 'category',
      label: '포털 사용 가이드',
      link: { type: 'doc', id: 'portal/index' },
      items: ['portal/apps', 'portal/delivery', 'portal/progressive', 'portal/observe', 'portal/team', 'portal/roles'],
    },
    'troubleshooting',
    {
      type: 'category',
      label: '운영자 가이드',
      link: { type: 'doc', id: 'operator/index' },
      items: ['operator/observability', 'operator/tenant-registration', 'operator/reconcile', 'operator/drift'],
    },
  ],
};

export default sidebars;
