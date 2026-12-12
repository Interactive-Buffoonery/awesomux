import test from "node:test";
import assert from "node:assert/strict";
import { validatePullRequest } from "../validate-pr-body.mjs";

const body = `## Why
Keep focus in the selected pane.

## What's Included
- Update the sidebar.

## UI / UX
Keyboard navigation.

## Notes
Models: None
`;
const product = ["Sources/awesoMux/Views/SidebarView.swift"];
const explanation = "Docs: No change because the existing shortcut still focuses the selected pane.";

test("a feature needs a guide edit even when the author gives a reason to skip it", () => {
  for (const title of ["feat: add a command", "feat(panes)!: change how splits work"]) {
    const pr = { title, files: product, body: body + explanation };
    assert.match(validatePullRequest(pr).errors.join(" "), /docs\/guide\.md/);
    assert.equal(validatePullRequest({ ...pr, body, files: [...product, "docs/guide.md"] }).valid, true);
  }
});

test("product fixes can explain unchanged instructions in Notes, outside template comments", () => {
  const pr = { title: "fix(sidebar): preserve focus", files: product, body };
  for (const note of ["", "Docs: N/A", `<!-- ${explanation} -->`]) {
    assert.match(validatePullRequest({ ...pr, body: body + note }).errors.join(" "), /Docs:/);
  }
  assert.equal(validatePullRequest({ ...pr, body: body + explanation }).valid, true);
  assert.equal(validatePullRequest({ ...pr, files: ["script/preflight.sh"] }).valid, true);
});
