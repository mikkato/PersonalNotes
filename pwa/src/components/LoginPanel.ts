/**
 * Minimal login / register panel — gates the app until an E2EE session exists.
 * Register sends verifier + kdfParams (pncore handshake); MK stays client-side,
 * recovery kit downloads automatically (PROTOCOL §1).
 */
import { h, clear } from './h';
import type { AppSession } from '../lib/session';

export interface LoginPanel {
  root: HTMLElement;
  destroy(): void;
}

export function mountLoginPanel(mountEl: HTMLElement, session: AppSession, onDone: () => void): LoginPanel {
  const email = h('input#pn-email', { type: 'email', placeholder: 'email', autocomplete: 'username', required: true }) as HTMLInputElement;
  const password = h('input#pn-password', { type: 'password', placeholder: 'пароль', autocomplete: 'current-password', required: true }) as HTMLInputElement;
  const invite = h('input#pn-invite', { type: 'text', placeholder: 'код приглашения (регистрация)', hidden: true }) as HTMLInputElement;
  const err = h('div.pn-error', { role: 'alert' });
  const submit = h('button.pn-submit', { type: 'button' }, 'Войти') as HTMLButtonElement;
  const toggle = h('button.pn-toggle', { type: 'button' }, 'Нет аккаунта? Зарегистрироваться');
  let mode: 'login' | 'register' = 'login';

  const setMode = (m: 'login' | 'register') => {
    mode = m;
    invite.hidden = m === 'login';
    submit.textContent = m === 'login' ? 'Войти' : 'Создать аккаунт';
    toggle.textContent = m === 'login' ? 'Нет аккаунта? Зарегистрироваться' : 'Уже есть аккаунт? Войти';
    err.textContent = '';
  };
  toggle.addEventListener('click', () => setMode(mode === 'login' ? 'register' : 'login'));

  const doSubmit = async () => {
    err.textContent = '';
    submit.disabled = true;
    submit.textContent = 'Выводим ключ…'; // Argon2id 64MiB ~2–5s (browser tab stays responsive via async)
    try {
      if (mode === 'login') await session.login(email.value.trim(), password.value);
      else await session.register({ inviteCode: invite.value.trim(), email: email.value.trim(), password: password.value });
      onDone();
    } catch (e) {
      err.textContent = (e as Error).message || 'ошибка';
    } finally {
      submit.disabled = false;
      setMode(mode);
    }
  };
  submit.addEventListener('click', () => void doSubmit());
  password.addEventListener('keydown', (ev) => {
    if ((ev as KeyboardEvent).key === 'Enter') void doSubmit();
  });

  const root = h(
    'div.pn-login',
    { role: 'dialog', 'aria-label': 'Вход' },
    h(
      'div.pn-login__brand',
      {},
      h('img.pn-login__logo', { src: '/favicon.svg', alt: '', width: 48, height: 48 }),
      h('h1', {}, 'PersonalNotes'),
      h('p.pn-login__tagline', {}, 'Заметки с end-to-end шифрованием. Ключ — только у вас.'),
    ),
    email,
    password,
    invite,
    submit,
    toggle,
    err,
    h('p.pn-login__foot', {}, 'Данные шифруются до отправки на сервер'),
  );
  clear(mountEl);
  mountEl.appendChild(root);
  if (session.api.emailHint) email.value = session.api.emailHint;

  return {
    root,
    destroy() {
      root.remove();
    },
  };
}
