/**
 * Dependency-light hyperscript. h('div#id.cls', {attrs}, ...children).
 * Children: strings/numbers → text nodes; Node → appended; array → flatten;
 * null/undefined/false → skipped.
 */

type Child = string | number | Node | Child[] | null | undefined | false;

type Attrs = Record<string, string | number | boolean | ((ev: Event) => void) | Record<string, string> | null | undefined>;

const SVG_NS = 'http://www.w3.org/2000/svg';

function applyAttrs(el: Element, attrs: Attrs): void {
  for (const [rawKey, value] of Object.entries(attrs)) {
    if (value === null || value === undefined || value === false) continue;
    if (rawKey === 'class') {
      el.setAttribute('class', String(value));
    } else if (rawKey.startsWith('on') && typeof value === 'function') {
      el.addEventListener(rawKey.slice(2).toLowerCase(), value as EventListener);
    } else if (rawKey === 'dataset' && typeof value === 'object') {
      Object.assign((el as HTMLElement).dataset, value as Record<string, string>);
    } else if (rawKey === 'style' && typeof value === 'string') {
      (el as HTMLElement).style.cssText = value;
    } else if (rawKey === 'inert') {
      (el as HTMLElement).inert = Boolean(value);
    } else if (typeof value === 'boolean') {
      if (value) el.setAttribute(rawKey, '');
    } else {
      el.setAttribute(rawKey, String(value));
    }
  }
}

function appendChild(el: Element, child: Child): void {
  if (child === null || child === undefined || child === false) return;
  if (Array.isArray(child)) {
    for (const c of child) appendChild(el, c);
  } else if (child instanceof Node) {
    el.appendChild(child);
  } else {
    el.appendChild(document.createTextNode(String(child)));
  }
}

export function h(
  tag: string,
  attrs?: Attrs | Node | null,
  ...children: Child[]
): HTMLElement {
  // parse tag#id.class1.class2 (also plain "div.cls")
  const parts = tag.split(/(?=[#.])/);
  const tagName = parts[0] || 'div';
  const isSvg = tagName === 'svg';
  const node = isSvg
    ? document.createElementNS(SVG_NS, tagName)
    : document.createElement(tagName);
  const el = node as HTMLElement;
  for (const p of parts.slice(1)) {
    if (p.startsWith('#')) el.id = p.slice(1);
    else if (p.startsWith('.')) {
      for (const c of p.slice(1).split('.')) if (c) el.classList.add(c);
    }
  }
  if (attrs && !(attrs instanceof Node)) applyAttrs(el, attrs);
  if (attrs instanceof Node) appendChild(el, attrs);
  for (const c of children) appendChild(el, c);
  return el;
}

export function clear(node: Element): void {
  while (node.firstChild) node.removeChild(node.firstChild);
}
