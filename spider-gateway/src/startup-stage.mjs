import { appendFileSync, mkdirSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import path from "node:path";

// Startup stage breadcrumbs persisted synchronously: a native
// SIGABRT during bundle evaluation / catalog leaves no JS stack,
// and the Swift breadcrumb stops at "catalog request sent".
// This file is the only record of how far the gateway got.
// Stage names + counts only, never URLs or credentials.
let stageFile = null;

export function setStartupStageFile(file) {
  stageFile = file || null;
  if (!stageFile) return;
  try {
    mkdirSync(path.dirname(stageFile), { recursive: true });
    // Rotate the previous session aside instead of truncating:
    // after a crash the user relaunches first and exports the
    // diagnostic second, so the crashed session's stages must
    // survive this start (diagnostic reads prev + current).
    try {
      renameSync(stageFile,
        stageFile.replace(/\.log$/, ".prev.log"));
    } catch {}
    writeFileSync(stageFile, "");
  } catch {
    stageFile = null;
  }
}

export function recordStage(stage) {
  if (!stageFile) return;
  try {
    appendFileSync(stageFile,
      `${new Date().toISOString()} ${stage}\n`);
    // Cap growth: stages are startup-only, but catalog/invoke
    // retries can repeat them for a whole session.
    if (statSync(stageFile).size > 64 * 1024) {
      const lines = readFileSync(stageFile, "utf8")
        .split("\n").filter(Boolean).slice(-48);
      writeFileSync(stageFile, lines.join("\n") + "\n");
    }
  } catch {}
}
