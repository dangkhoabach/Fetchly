// In every page once allowed: an Option-click on a link means the user wants
// the browser itself to download it, so Fetchly leaves that download alone.
document.addEventListener(
  "click",
  (event) => {
    if (event.altKey) chrome.runtime.sendMessage({ type: "optionClick" }).catch(() => {});
  },
  true,
);
