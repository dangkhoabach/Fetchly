// Fills elements marked data-i18n="key" (text) and data-i18n-title="key"
// with the browser's language of the extension's strings.

export function t(key: string, ...substitutions: string[]): string {
  return chrome.i18n.getMessage(key, substitutions) || key;
}

export function localize(root: ParentNode = document): void {
  for (const element of root.querySelectorAll<HTMLElement>("[data-i18n]")) {
    element.textContent = t(element.dataset.i18n!);
  }
  for (const element of root.querySelectorAll<HTMLElement>("[data-i18n-title]")) {
    element.title = t(element.dataset.i18nTitle!);
  }
  document.documentElement.lang = chrome.i18n.getUILanguage();
}
