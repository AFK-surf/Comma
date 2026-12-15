export const usePointerPressFeedback = <_T extends HTMLElement>() =>
  ({
    "data-no-press-feedback": true,
  }) as const;
