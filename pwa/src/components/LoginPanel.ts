/**
 * Minimal login / register panel — gates the app until an E2EE session exists.
 * Register sends verifier + kdfParams (pncore handshake); MK stays client-side.
 * No kit is minted in the PWA (D1): after register without kitFp we surface the
 * session's one-shot pendingNotice pointing at the mobile app's Recovery Kit.
 */
import { h, clear } from './h';
import type { AppSession } from '../lib/session';

export interface LoginPanel {
  root: HTMLElement;
  destroy(): void;
}

export function mountLoginPanel(mountEl: HTMLElement, session: AppSession, onDone: () => void): LoginPanel {
  const email = h('input#pn-email', {
    type: 'email',
    placeholder: 'you@example.com',
    autocomplete: 'username',
    autocapitalize: 'none',
    spellcheck: 'false',
    required: true,
  }) as HTMLInputElement;
  const password = h('input#pn-password', {
    type: 'password',
    placeholder: 'пароль',
    autocomplete: 'current-password',
    required: true,
  }) as HTMLInputElement;
  const invite = h('input#pn-invite', {
    type: 'text',
    placeholder: 'код приглашения',
    autocomplete: 'one-time-code',
    autocapitalize: 'characters',
    hidden: true,
  }) as HTMLInputElement;
  const err = h('div.pn-error', { role: 'alert' });
  const notice = h('div.pn-notice', { role: 'status', hidden: true });
  const continueBtn = h('button.pn-submit', { type: 'button', hidden: true }, 'Продолжить') as HTMLButtonElement;
  continueBtn.addEventListener('click', () => onDone());
  const submit = h('button.pn-submit', { type: 'submit' }, 'Войти') as HTMLButtonElement;
  const toggle = h('button.pn-toggle', { type: 'button' }, 'Нет аккаунта? Зарегистрироваться');
  const forgot = h('button.pn-toggle', { type: 'button' }, 'Код восстановления?');
  let mode: 'login' | 'register' = 'login';

  // Stripe-style: видимая подпись над полем; label[for] ↔ input id
  const emailField = h(
    'div.pn-field',
    {},
    h('label.pn-field__label', { for: 'pn-email' }, 'Электронная почта'),
    email,
  );
  const eye = h('button.pn-eye', {
    type: 'button',
    'aria-pressed': 'false',
    'aria-label': 'Показать пароль',
  }, '👁') as HTMLButtonElement;
  const pwWrap = h('div.pn-field__pw', {}, password, eye);
  const passwordField = h(
    'div.pn-field',
    {},
    h('label.pn-field__label', { for: 'pn-password' }, 'Пароль'),
    pwWrap,
  );
  const inviteField = h(
    'div.pn-field',
    {},
    h('label.pn-field__label', { for: 'pn-invite' }, 'Код приглашения'),
    invite,
  );

  let submitting = false;
  const setMode = (m: 'login' | 'register') => {
    mode = m;
    invite.hidden = m === 'login';
    password.setAttribute('autocomplete', m === 'login' ? 'current-password' : 'new-password');
    submit.textContent = m === 'login' ? 'Войти' : 'Создать аккаунт';
    toggle.textContent = m === 'login' ? 'Нет аккаунта? Зарегистрироваться' : 'Уже есть аккаунт? Войти';
    forgot.hidden = m === 'register';
    err.textContent = '';
  };
  toggle.addEventListener('click', () => setMode(mode === 'login' ? 'register' : 'login'));

  // показать/скрыть пароль
  eye.addEventListener('click', () => {
    const shown = password.type === 'text';
    password.type = shown ? 'password' : 'text';
    eye.setAttribute('aria-pressed', shown ? 'false' : 'true');
    eye.setAttribute('aria-label', shown ? 'Показать пароль' : 'Скрыть пароль');
  });

  const doSubmit = async () => {
    if (submitting) return;
    submitting = true;
    err.textContent = '';
    submit.disabled = true;
    submit.setAttribute('aria-busy', 'true'); // Argon2id 64MiB ~2–5s
    submit.textContent = 'Выводим ключ…';
    try {
      if (mode === 'login') await session.login(email.value.trim(), password.value);
      else await session.register({ inviteCode: invite.value.trim(), email: email.value.trim(), password: password.value });
      // one-shot честное уведомление после регистрации без Recovery Kit:
      // читаем ровно один раз, показываем в карточке, onDone — после «Продолжить».
      const n = session.pendingNotice;
      if (n) {
        notice.textContent = n;
        notice.hidden = false;
        continueBtn.hidden = false;
        form.hidden = true; // карточка показывает только честное уведомление
        hlinks.hidden = true;
        continueBtn.focus();
      } else {
        onDone();
      }
    } catch (e) {
      err.textContent = (e as Error).message || 'ошибка';
    } finally {
      submitting = false;
      submit.disabled = false;
      submit.removeAttribute('aria-busy');
      setMode(mode);
    }
  };

  // настоящий <form>: Enter из любого поля отправляет, менеджер паролей счастлив
  const form = h('form.pn-form', {}, emailField, passwordField, inviteField, submit, err);
  form.addEventListener('submit', (ev) => {
    ev.preventDefault();
    void doSubmit();
  });
  const hlinks = h('div.pn-login__links', {}, toggle, forgot);

  // ── модалка «Код восстановления?» — информационная, без действий входа
  let modal: HTMLElement | null = null;
  const onModalKey = (ev: KeyboardEvent) => {
    if (ev.key === 'Escape') closeModal();
  };
  const closeModal = () => {
    if (!modal) return;
    document.removeEventListener('keydown', onModalKey);
    modal.remove();
    modal = null;
    forgot.focus();
  };
  const openModal = () => {
    if (modal) return;
    const closeBtn = h('button.pn-modal__close', { type: 'button' }, 'Понятно');
    closeBtn.addEventListener('click', closeModal);
    modal = h(
      'div.pn-modal-backdrop',
      {},
      h(
        'div.pn-modal',
        { role: 'dialog', 'aria-modal': 'true', 'aria-labelledby': 'pn-recovery-title' },
        h('h2#pn-recovery-title', {}, 'Recovery Kit'),
        h('p', {}, 'Recovery Kit создаётся в мобильном приложении PersonalNotes и хранится только у вас — на сервере его копии нет.'),
        h('p', {}, 'Забыли пароль? Восстановление доступа — только через Recovery Kit в мобильном приложении (раздел «Восстановление»). Без кода восстановления заметки не восстановить: ключ не покидает устройство.'),
        closeBtn,
      ),
    );
    modal.addEventListener('click', (ev) => {
      if (ev.target === modal) closeModal();
    });
    document.addEventListener('keydown', onModalKey);
    document.body.appendChild(modal);
    closeBtn.focus();
  };
  forgot.addEventListener('click', openModal);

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
    notice,
    form,
    continueBtn,
    hlinks,
    h('p.pn-login__foot', {}, 'Данные шифруются до отправки на сервер'),
  );
  clear(mountEl);
  mountEl.appendChild(root);
  if (session.api.emailHint) email.value = session.api.emailHint;
  email.focus(); // autofocus: курсор сразу в первом поле

  return {
    root,
    destroy() {
      if (modal) closeModal();
      root.remove();
    },
  };
}
