// Small line icons drawn on a 24-point grid, in the spirit of the app's SF Symbols.

import { kindOf } from "./rules.ts";

const paths = {
  file: "M6 3h8l4 4v14H6z M14 3v4h4",
  video: "M4 6h16v12H4z M10 9.5v5l4.5-2.5z",
  audio: "M9 17V6l10-2v11 M9 17a2.5 2.5 0 1 1-5 0 2.5 2.5 0 0 1 5 0z M19 15a2.5 2.5 0 1 1-5 0 2.5 2.5 0 0 1 5 0z",
  archive: "M3 6h18v4H3z M5 10v9h14v-9 M10 14h4",
  disc: "M12 3a9 9 0 1 1 0 18 9 9 0 0 1 0-18z M12 9.5a2.5 2.5 0 1 1 0 5 2.5 2.5 0 0 1 0-5z",
  image: "M4 5h16v14H4z M4 16l5-5 4 4 2.5-2.5L20 17 M15.5 8.5a1.5 1.5 0 1 1 0 3 1.5 1.5 0 0 1 0-3z",
  document: "M6 3h8l4 4v14H6z M14 3v4h4 M9 12h6 M9 15.5h6",
  program: "M4 4h7v7H4z M13 4h7v7h-7z M4 13h7v7H4z M13 13h7v7h-7z",
  pause: "M9 6v12 M15 6v12",
  resume: "M8 5.5v13L18.5 12z",
  check: "M5 12.5l4.5 4.5L19 7.5",
  alert: "M12 3a9 9 0 1 1 0 18 9 9 0 0 1 0-18z M12 7.5v6 M12 16.5v.5",
} as const;

export type IconName = keyof typeof paths;

export function icon(name: IconName, className = "icon"): SVGSVGElement {
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  svg.setAttribute("viewBox", "0 0 24 24");
  svg.setAttribute("class", className);
  svg.setAttribute("aria-hidden", "true");
  const path = document.createElementNS("http://www.w3.org/2000/svg", "path");
  path.setAttribute("d", paths[name]);
  svg.append(path);
  return svg;
}

/** The icon for a file by its name: a disc for disk images, a box for other archives. */
export function fileIcon(name: string): IconName {
  const kind = kindOf(name);
  if (kind === "archive") return /\.(dmg|iso|img)$/i.test(name) ? "disc" : "archive";
  return kind ?? "file";
}
