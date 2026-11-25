// 포털 디자인 토큰을 가이드 사이트로 옮긴다 (guide-site G8).
//
// 원본: telos-portal/frontend/src/design/tokens.css (작업 공간의 형제 저장소)
// 결과: site/src/css/telos-tokens.css
//
// 포털은 어두운 색을 @media (prefers-color-scheme: dark) 안의 :root:not([data-theme='light']) 로 켠다.
// Docusaurus 는 html[data-theme] 로 바꾸므로, OS 가 밝은데 사이트에서 어둡게를 고르면 포털 규칙이 걸리지 않는다.
// 그래서 같은 값을 :root[data-theme='dark'] 블록으로 한 번 더 만든다.
//
// 실행: npm run sync-tokens [-- <tokens.css 경로>]

import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const siteDir = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const source = resolve(process.argv[2] ?? resolve(siteDir, '../../telos-portal/frontend/src/design/tokens.css'));
const target = resolve(siteDir, 'src/css/telos-tokens.css');

const css = readFileSync(source, 'utf8');

const DARK_OPEN = "@media (prefers-color-scheme: dark) {\n  :root:not([data-theme='light']) {";
const start = css.indexOf(DARK_OPEN);
if (start < 0) {
  console.error(`[sync-tokens] 어두운 색 블록을 찾지 못했습니다. 포털 토큰 구조가 바뀌었는지 확인하세요: ${source}`);
  process.exit(1);
}
const bodyStart = start + DARK_OPEN.length;
const bodyEnd = css.indexOf('\n  }', bodyStart);
if (bodyEnd < 0) {
  console.error('[sync-tokens] 어두운 색 블록의 끝을 찾지 못했습니다');
  process.exit(1);
}
const darkBody = css
  .slice(bodyStart, bodyEnd)
  .split('\n')
  .map((line) => line.replace(/^ {2}/, ''))
  .join('\n');

let revision = 'unknown';
try {
  revision = execFileSync('git', ['-C', dirname(source), 'log', '-1', '--format=%h', '--', source], { encoding: 'utf8' }).trim() || 'unknown';
} catch {
  // git 이 없거나 저장소 밖이면 unknown 으로 남긴다
}

const header = `/*
 * 자동 생성 파일. 직접 고치지 않는다. npm run sync-tokens 로 다시 만든다.
 * 원본: telos-portal/frontend/src/design/tokens.css @ ${revision}
 */
`;

const out = `${header}${css.trimEnd()}

/* Docusaurus 색 모드 선택(html[data-theme='dark'])용. 위 어두운 색 블록과 같은 값이다 */
:root[data-theme='dark'] {${darkBody}
}
`;

writeFileSync(target, out);
console.log(`[sync-tokens] ${target} (포털 ${revision})`);
