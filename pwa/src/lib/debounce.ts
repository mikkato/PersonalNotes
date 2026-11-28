/** Trailing-edge debounce with injectable scheduler (fake timers in tests). */

export interface Scheduler {
  setTimeout: (cb: () => void, ms: number) => ReturnType<typeof setTimeout>;
  clearTimeout: (h: ReturnType<typeof setTimeout>) => void;
}

export interface Debounced {
  (): void;
  cancel(): void;
  flush(): void;
  readonly pending: boolean;
}

export function debounce(fn: () => void, ms: number, scheduler: Scheduler = globalThis): Debounced {
  let handle: ReturnType<typeof setTimeout> | null = null;
  const wrapped = (() => {
    if (handle !== null) scheduler.clearTimeout(handle);
    handle = scheduler.setTimeout(() => {
      handle = null;
      fn();
    }, ms);
  }) as Debounced;
  wrapped.cancel = () => {
    if (handle !== null) {
      scheduler.clearTimeout(handle);
      handle = null;
    }
  };
  wrapped.flush = () => {
    if (handle !== null) {
      scheduler.clearTimeout(handle);
      handle = null;
      fn();
    }
  };
  Object.defineProperty(wrapped, 'pending', { get: () => handle !== null });
  return wrapped;
}

/** Debounce for value-producing calls (e.g. search input) — trailing, latest value wins. */
export function debounceValue<A extends unknown[]>(
  fn: (...args: A) => void,
  ms: number,
  scheduler: Scheduler = globalThis,
): ((...args: A) => void) & { cancel(): void; flush(): void } {
  let handle: ReturnType<typeof setTimeout> | null = null;
  let lastArgs: A | null = null;
  const invoke = () => {
    handle = null;
    if (lastArgs) fn(...lastArgs);
    lastArgs = null;
  };
  const wrapped = ((...args: A) => {
    lastArgs = args;
    if (handle !== null) scheduler.clearTimeout(handle);
    handle = scheduler.setTimeout(invoke, ms);
  }) as ((...args: A) => void) & { cancel(): void; flush(): void };
  wrapped.cancel = () => {
    if (handle !== null) scheduler.clearTimeout(handle);
    handle = null;
    lastArgs = null;
  };
  wrapped.flush = () => {
    if (handle !== null) {
      scheduler.clearTimeout(handle);
      invoke();
    }
  };
  return wrapped;
}
