import { describe, it, expect, vi } from 'vitest';
import { mountLoginPanel } from '../src/components/LoginPanel';
import { initTheme, type ThemeEnv } from '../src/lib/theme';
import type { AppSession } from '../src/lib/session';

/** Минимальная заглушка AppSession — только то, что читает LoginPanel. */
function fakeSession(overrides: Partial<AppSession> = {}): AppSession {
  return {
    api: { emailHint: null } as unknown as AppSession['api'],
    login: vi.fn(async () => undefined),
    register: vi.fn(async () => undefined),
    pendingNotice: null,
    ...overrides,
  } as unknown as AppSession;
}

function mount(session: AppSession = fakeSession()) {
  const host = document.createElement('div');
  document.body.appendChild(host);
  const onDone = vi.fn();
  const panel = mountLoginPanel(host, session, onDone);
  return { host, panel, onDone, session };
}

describe('LoginPanel (wave-2 a11y/UX)', () => {
  it('видимые label[for] на всех полях', () => {
    const { host } = mount();
    for (const id of ['pn-email', 'pn-password', 'pn-invite']) {
      const label = host.querySelector<HTMLLabelElement>(`label.pn-field__label[for="${id}"]`);
      expect(label, `label for ${id}`).toBeTruthy();
      expect(label!.textContent?.trim().length).toBeGreaterThan(0);
    }
  });

  it('настоящий <form> с type=submit; submit-событие вызывает login', async () => {
    const { host, session } = mount();
    const form = host.querySelector('form.pn-form');
    const submit = host.querySelector<HTMLButtonElement>('button.pn-submit');
    expect(form).toBeTruthy();
    expect(submit!.type).toBe('submit');
    (host.querySelector('#pn-email') as HTMLInputElement).value = 'a@b.c';
    (host.querySelector('#pn-password') as HTMLInputElement).value = 'pw';
    form!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    await vi.waitFor(() => expect(session.login).toHaveBeenCalledWith('a@b.c', 'pw'));
  });

  it('глазок пароля: aria-pressed + type переключаются', () => {
    const { host } = mount();
    const eye = host.querySelector<HTMLButtonElement>('.pn-eye')!;
    const pw = host.querySelector('#pn-password') as HTMLInputElement;
    expect(eye.getAttribute('aria-pressed')).toBe('false');
    eye.click();
    expect(pw.type).toBe('text');
    expect(eye.getAttribute('aria-pressed')).toBe('true');
    eye.click();
    expect(pw.type).toBe('password');
    expect(eye.getAttribute('aria-pressed')).toBe('false');
  });

  it('фокус на email при монтировании (autofocus)', () => {
    const { host } = mount();
    expect(document.activeElement).toBe(host.querySelector('#pn-email'));
  });

  it('после register без кита: pendingNotice показан один раз, onDone отложен', async () => {
    let notice: string | null = 'Recovery Kit не создан: создайте его в мобильном приложении, без него забытый пароль = потеря заметок';
    const session = fakeSession({
      get pendingNotice() {
        const n = notice;
        notice = null;
        return n;
      },
    });
    const { host, onDone } = mount(session);
    const form = host.querySelector('form.pn-form')!;
    (host.querySelector('#pn-invite') as HTMLInputElement).value = 'INVITE';
    (host.querySelector('#pn-email') as HTMLInputElement).value = 'a@b.c';
    (host.querySelector('#pn-password') as HTMLInputElement).value = 'pw';
    // переключаемся в режим регистрации
    (host.querySelector('.pn-toggle') as HTMLElement).click();
    form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    await vi.waitFor(() => expect(session.register).toHaveBeenCalled());
    const el = host.querySelector('.pn-notice') as HTMLElement;
    expect(el.hidden).toBe(false);
    expect(el.textContent).toContain('Recovery Kit не создан');
    expect(onDone).not.toHaveBeenCalled();
    // «Продолжить» завершает разблокировку
    const cont = [...host.querySelectorAll<HTMLButtonElement>('button.pn-submit')].find(
      (b) => b.textContent === 'Продолжить',
    )!;
    expect(cont.hidden).toBe(false);
    cont.click();
    expect(onDone).toHaveBeenCalledTimes(1);
  });

  it('обычный login: notice скрыт, onDone вызван', async () => {
    const { host, onDone } = mount();
    const form = host.querySelector('form.pn-form')!;
    (host.querySelector('#pn-email') as HTMLInputElement).value = 'a@b.c';
    (host.querySelector('#pn-password') as HTMLInputElement).value = 'pw';
    form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
    await vi.waitFor(() => expect(onDone).toHaveBeenCalled());
    expect((host.querySelector('.pn-notice') as HTMLElement).hidden).toBe(true);
  });

  it('«Код восстановления?» открывает информационную модалку, Esc закрывает', () => {
    const { host, panel, session } = mount();
    const links = [...host.querySelectorAll<HTMLButtonElement>('.pn-toggle')];
    const forgot = links.find((b) => b.textContent?.includes('Код восстановления'))!;
    expect(forgot).toBeTruthy();
    forgot.click();
    const modal = document.querySelector('.pn-modal');
    expect(modal).toBeTruthy();
    expect(modal!.textContent).toContain('Recovery Kit');
    expect(modal!.textContent).toContain('мобильном приложении');
    // никаких действий входа/регистрации в модалке
    expect(modal!.querySelector('form, input')).toBeNull();
    document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
    expect(document.querySelector('.pn-modal')).toBeNull();
    expect(session.login).not.toHaveBeenCalled();
    panel.destroy();
  });
});

describe('theme-color meta синхронизирован с resolved-темой', () => {
  it('setTheme(dark) → meta[theme-color]=#17171a; light → #f7f7f5', () => {
    const meta = document.createElement('meta');
    meta.name = 'theme-color';
    meta.content = '#f7f7f5';
    document.head.appendChild(meta);
    const env: ThemeEnv = {
      root: document.documentElement,
      storage: { getItem: () => null, setItem: () => {}, removeItem: () => {} },
      matchMedia: null,
    };
    const c = initTheme(env);
    c.setTheme('dark');
    expect(document.querySelector('meta[name="theme-color"]')!.getAttribute('content')).toBe('#17171a');
    c.setTheme('amoled');
    expect(document.querySelector('meta[name="theme-color"]')!.getAttribute('content')).toBe('#000000');
    c.setTheme('light');
    expect(document.querySelector('meta[name="theme-color"]')!.getAttribute('content')).toBe('#f7f7f5');
    meta.remove();
  });
});
