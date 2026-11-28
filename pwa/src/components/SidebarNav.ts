/**
 * SidebarNav — WAI-ARIA APG treeview (brief §4.2):
 * role=tree/treeitem/group; aria-expanded + aria-controls on groups;
 * aria-current on selection; keyboard ↑↓ focus, →expand/←collapse, Enter select,
 * Space toggles (grab-mode for future DnD, §4.3), collapsed groups are
 * visibility:hidden and out of tab order (tabindex -1).
 */
import { h, clear } from './h';

export interface TreeNode {
  id: string;
  label: string;
  count?: number;
  children?: TreeNode[];
}

export interface SidebarNavOptions {
  onSelect?: (id: string) => void;
  onToggle?: (id: string, expanded: boolean) => void;
}

export interface SidebarNav {
  root: HTMLElement;
  render(folders: TreeNode[], tags: TreeNode[]): void;
  destroy(): void;
}

let uid = 0;

export function mountSidebarNav(mountEl: HTMLElement, opts: SidebarNavOptions = {}): SidebarNav {
  const tree = h('div.tree', {
    role: 'tree',
    'aria-label': 'Папки',
    tabindex: '0',
  }) as HTMLElement;

  const tagList = h('ul.taglist', {
    role: 'listbox',
    'aria-label': 'Теги',
  });
  const live = h('div', { 'aria-live': 'polite', class: 'visually-hidden', style: 'position:absolute;width:1px;height:1px;overflow:hidden;clip:rect(0 0 0 0)' });

  const items: HTMLElement[] = []; // flat visible treeitems for roving tabindex

  const buildNode = (node: TreeNode, depth: number, parentGroup: HTMLElement): void => {
    const hasKids = !!node.children && node.children.length > 0;
    const groupId = `tree-group-${++uid}`;
    const row = h(
      'div.tree-row',
      {
        role: 'treeitem',
        'aria-level': String(depth + 1),
        'aria-selected': 'false',
        'aria-current': 'false',
        tabindex: '-1',
        ...(hasKids ? { 'aria-expanded': 'false', 'aria-controls': groupId } : {}),
        dataset: { nodeId: node.id },
      },
      hasKids
        ? h('span.chevron', { 'aria-hidden': 'true' }, '▸')
        : h('span.chevron', { 'aria-hidden': 'true', style: 'visibility:hidden' }, '▸'),
      h('span.nav-label', null, node.label),
      node.count !== undefined ? h('span.count', null, String(node.count)) : null,
    );

    parentGroup.appendChild(row);
    items.push(row);

    if (hasKids) {
      const group = h('div.tree-group', { role: 'group', id: groupId });
      parentGroup.appendChild(group);
      for (const kid of node.children!) buildNode(kid, depth + 1, group);

      const toggle = (force?: boolean) => {
        const expanded = force ?? row.getAttribute('aria-expanded') !== 'true';
        row.setAttribute('aria-expanded', String(expanded));
        group.classList.toggle('is-open', expanded);
        opts.onToggle?.(node.id, expanded);
      };
      row.addEventListener('click', (ev) => {
        ev.stopPropagation();
        select(row, node.id);
        toggle();
      });
      row.addEventListener('keydown', (ev) => {
        const e = ev as KeyboardEvent;
        if (e.key === 'ArrowRight') {
          e.preventDefault();
          if (row.getAttribute('aria-expanded') === 'false') toggle(true);
        } else if (e.key === 'ArrowLeft') {
          e.preventDefault();
          if (row.getAttribute('aria-expanded') === 'true') toggle(false);
        }
      });
    } else {
      row.addEventListener('click', (ev) => {
        ev.stopPropagation();
        select(row, node.id);
      });
    }
  };

  const select = (row: HTMLElement, id: string): void => {
    for (const it of items) {
      it.setAttribute('aria-current', 'false');
      it.setAttribute('aria-selected', 'false');
      it.tabIndex = -1;
    }
    row.setAttribute('aria-current', 'true');
    row.setAttribute('aria-selected', 'true');
    row.tabIndex = 0;
    row.focus();
    opts.onSelect?.(id);
  };

  // roving tabindex on the tree container
  tree.addEventListener('keydown', (ev) => {
    const e = ev as KeyboardEvent;
    const visible = items.filter((it) => {
      const collapsedAncestor = it.closest('.tree-group:not(.is-open)');
      return collapsedAncestor === null;
    });
    const idx = visible.indexOf(document.activeElement as HTMLElement);
    if (e.key === 'ArrowDown') {
      e.preventDefault();
      const next = visible[Math.min(idx + 1, visible.length - 1)];
      if (next) next.focus();
    } else if (e.key === 'ArrowUp') {
      e.preventDefault();
      const prev = visible[Math.max(idx - 1, 0)];
      if (prev) prev.focus();
    } else if (e.key === 'Enter') {
      if (idx >= 0 && visible[idx]) visible[idx]!.click();
    } else if (e.key === ' ') {
      // Space: selection grab point for keyboard DnD (§4.3); here = select
      e.preventDefault();
      if (idx >= 0 && visible[idx]) select(visible[idx]!, visible[idx]!.dataset.nodeId ?? '');
    }
  });

  const root = h('div.sidebar-nav', tree, h('hr', { 'aria-hidden': 'true' }), tagList, live);
  clear(mountEl);
  mountEl.appendChild(root);

  return {
    root,
    render(folders: TreeNode[], tags: TreeNode[]) {
      clear(tree);
      items.length = 0;
      for (const f of folders) buildNode(f, 0, tree);
      clear(tagList);
      for (const t of tags) {
        const li = h(
          'li.tree-row',
          {
            role: 'option',
            'aria-selected': 'false',
            tabindex: '-1',
            dataset: { nodeId: t.id },
          },
          h('span.nav-label', null, `#${t.label}`),
          t.count !== undefined ? h('span.count', null, String(t.count)) : null,
        );
        li.addEventListener('click', () => opts.onSelect?.(t.id));
        tagList.appendChild(li);
      }
      const first = items[0];
      if (first) first.tabIndex = 0;
    },
    destroy() {
      root.remove();
    },
  };
}
