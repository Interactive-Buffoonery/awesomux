import { readFileSync } from "node:fs";

const file = "docs/guide.md";
const lines = readFileSync(file, "utf8").split("\n");
const anchors = new Set();
const links = [];
let chapters = 0;
let inCode = false;

function fail(index, message) {
  throw new Error(`${file}:${index + 1}: ${message}`);
}

if (lines[0] !== "# awesoMux field guide") fail(0, "Keep the field guide title.");
for (const [index, line] of lines.entries()) {
  if (line.startsWith("```")) inCode = !inCode;
  if (inCode || index === 0) continue;
  if (line.startsWith("#")) {
    const match = line.match(/^(##|###) ([A-Za-z0-9]+(?:[ -][A-Za-z0-9]+)*)$/);
    if (!match) fail(index, "Use plain words for chapter (##) and task (###) headings.");
    const id = match[2].toLowerCase().replaceAll(" ", "-");
    if (anchors.has(id)) fail(index, `Duplicate heading #${id}.`);
    anchors.add(id);
    if (match[1] === "##") chapters++;
    if (!chapters || lines[index + 1] !== "" || !lines[index + 2] || lines[index + 2].startsWith("#")) {
      fail(index, "Start each chapter or task with a blank line and a short introduction.");
    }
  }
  if (line.includes("![") && !/^!\[(?!\s*\])[^\]]+\]\(https:\/\/awesomux\.app\/assets\/img\/[\w-]+\.(png|webp|jpg)(?: "[^"]+")?\)$/.test(line)) {
    fail(index, "Put each screenshot on its own line with alt text and an awesomux.app image URL.");
  }
  for (const [, url] of line.matchAll(/\]\(([^ )]+)/g)) {
    if (url.startsWith("#")) links.push({ index, id: url.slice(1) });
    else if (!url.startsWith("https://")) fail(index, `Use a heading link or an https URL: ${url}`);
  }
}
if (!chapters || inCode) fail(lines.length - 1, "Check the guide chapters and code fences.");
for (const { index, id } of links) {
  if (!anchors.has(id)) fail(index, `Missing heading #${id}.`);
}
console.log(`Field guide: ${chapters} chapters, ${anchors.size - chapters} tasks.`);
