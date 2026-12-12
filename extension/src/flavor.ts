// Which build this is. The build writes the real value in each one.
// "chromium": the Chrome Web Store and Edge build, which leaves YouTube
// alone and doesn't look for media in pages. "firefox": everything.
export const flavor: "chromium" | "firefox" = "chromium";
