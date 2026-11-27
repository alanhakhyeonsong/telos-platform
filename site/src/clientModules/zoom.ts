/*
 * 본문 그림 크게보기. 캡처 이미지(.markdown img)와 Mermaid 다이어그램을 누르면 화면 가운데 팝업으로 크게 띄운다.
 * 플러그인 의존성 없이 문서 전체에 클릭 위임을 건다. Mermaid 는 페이지가 뜬 뒤 비동기로 그려지므로
 * 요소마다 리스너를 다는 대신 위임으로 받는다. 링크 안의 이미지는 링크 동작을 따르므로 제외한다.
 */
import type { ClientModule } from '@docusaurus/types';
import ExecutionEnvironment from '@docusaurus/ExecutionEnvironment';

const TARGET_SELECTOR = '.markdown img, .docusaurus-mermaid-container svg';
const MARK_ATTR = 'data-zoomable';
const OVERLAY_CLASS = 'telos-zoom';
const CLOSE_LABEL = '닫기';
const HINT_LABEL = '크게 보기';

let overlay: HTMLDivElement | null = null;
let lastFocus: HTMLElement | null = null;

function findTarget(node: EventTarget | null): Element | null {
  if (!(node instanceof Element)) return null;
  const el = node.closest(TARGET_SELECTOR) ?? node.closest('.docusaurus-mermaid-container')?.querySelector('svg') ?? null;
  if (!el || el.closest('a') || el.closest(`.${OVERLAY_CLASS}`)) return null;
  return el;
}

function close(): void {
  if (!overlay) return;
  overlay.remove();
  overlay = null;
  document.documentElement.style.removeProperty('overflow');
  document.removeEventListener('keydown', onKeydown, true);
  lastFocus?.focus();
  lastFocus = null;
}

function onKeydown(e: KeyboardEvent): void {
  if (e.key === 'Escape') {
    e.preventDefault();
    close();
  }
}

function open(target: Element): void {
  close();
  lastFocus = document.activeElement instanceof HTMLElement ? document.activeElement : null;

  overlay = document.createElement('div');
  overlay.className = OVERLAY_CLASS;
  overlay.setAttribute('role', 'dialog');
  overlay.setAttribute('aria-modal', 'true');

  const frame = document.createElement('div');
  frame.className = `${OVERLAY_CLASS}__frame`;

  if (target instanceof HTMLImageElement) {
    const img = document.createElement('img');
    img.src = target.currentSrc || target.src;
    img.alt = target.alt;
    overlay.setAttribute('aria-label', target.alt || HINT_LABEL);
    frame.appendChild(img);
  } else {
    // Mermaid SVG 는 자기 id 로 범위를 잡은 <style> 을 품고 있어 복제본에도 그대로 적용된다
    const svg = target.cloneNode(true) as SVGElement;
    svg.removeAttribute('style');
    svg.removeAttribute('width');
    svg.removeAttribute('height');
    svg.removeAttribute(MARK_ATTR);
    svg.removeAttribute('tabindex');
    svg.removeAttribute('role');
    frame.classList.add(`${OVERLAY_CLASS}__frame--diagram`);
    overlay.setAttribute('aria-label', '다이어그램 크게 보기');
    frame.appendChild(svg);
  }

  const closeBtn = document.createElement('button');
  closeBtn.type = 'button';
  closeBtn.className = `${OVERLAY_CLASS}__close`;
  closeBtn.setAttribute('aria-label', CLOSE_LABEL);
  closeBtn.textContent = '×';
  closeBtn.addEventListener('click', close);

  // 그림 바깥(배경)을 누르면 닫는다. 그림 위 클릭은 닫지 않는다
  overlay.addEventListener('click', (e) => {
    if (e.target === overlay || e.target === frame) close();
  });

  overlay.append(frame, closeBtn);
  document.body.appendChild(overlay);
  document.documentElement.style.overflow = 'hidden';
  document.addEventListener('keydown', onKeydown, true);
  closeBtn.focus();
}

// 키보드 사용자도 열 수 있게 대상에 포커스·역할을 붙인다
function markTargets(): void {
  document.querySelectorAll(TARGET_SELECTOR).forEach((el) => {
    if (el.hasAttribute(MARK_ATTR) || el.closest('a')) return;
    el.setAttribute(MARK_ATTR, '');
    el.setAttribute('tabindex', '0');
    el.setAttribute('role', 'button');
    el.setAttribute('aria-label', `${el.getAttribute('alt') || '다이어그램'} ${HINT_LABEL}`);
  });
}

if (ExecutionEnvironment.canUseDOM) {
  document.addEventListener('click', (e) => {
    if (e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey) return;
    const target = findTarget(e.target);
    if (!target) return;
    e.preventDefault();
    open(target);
  });

  document.addEventListener('keydown', (e) => {
    if (e.key !== 'Enter' && e.key !== ' ') return;
    const el = e.target;
    if (!(el instanceof Element) || !el.hasAttribute(MARK_ATTR) || overlay) return;
    e.preventDefault();
    open(el);
  });

  // Mermaid 는 라우트 전환 뒤 비동기로 SVG 를 그린다. 새로 생긴 대상에 표시를 붙인다
  let pending = 0;
  new MutationObserver(() => {
    if (pending) return;
    pending = window.requestAnimationFrame(() => {
      pending = 0;
      markTargets();
    });
  }).observe(document.body, { childList: true, subtree: true });
}

const module: ClientModule = {
  onRouteDidUpdate() {
    close();
    markTargets();
  },
};

export default module;
