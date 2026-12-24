interface PluginAction {
  kind: "copy" | "open_url" | "run";
  text?: string;
  url?: string;
  actionId?: string;
  payload?: string;
}

interface PluginItem {
  id: string;
  title: string;
  subtitle?: string;
  keywords?: string;
  action: PluginAction;
}

function loadNotes(): string[] {
  const raw = splatter_storage_get("notes");
  if (raw === null || raw === undefined || raw.length === 0) return [];
  try {
    const parsed = JSON.parse(raw);
    if (Array.isArray(parsed)) {
      const out: string[] = [];
      for (let i = 0; i < parsed.length; i += 1) {
        if (typeof parsed[i] === "string") out.push(parsed[i]);
      }
      return out;
    }
  } catch (e) {
    return [];
  }
  return [];
}

function saveNotes(notes: string[]): void {
  splatter_storage_set("notes", JSON.stringify(notes));
}

function runAction(): PluginAction {
  if (splatter_action_id === "add") {
    const body = splatter_payload.trim();
    if (body.length === 0) {
      return { kind: "copy", text: "" };
    }
    const notes = loadNotes();
    notes.unshift(splatter_payload);
    const capped = notes.length > 50 ? notes.slice(0, 50) : notes;
    saveNotes(capped);
    return { kind: "copy", text: splatter_payload };
  }
  if (splatter_action_id === "clear") {
    splatter_storage_set("notes", "[]");
    return { kind: "copy", text: "Cleared scratch notes" };
  }
  return { kind: "copy", text: "" };
}

function runQuery(): PluginItem[] {
  const raw = splatter_query.trim();
  const items: PluginItem[] = [];
  if (raw.startsWith("note ")) {
    const body = raw.slice(5).trim();
    if (body.length > 0) {
      items.push({
        id: "scratch-notes:add",
        title: "Save note: " + body,
        subtitle: "Stored locally in plugin storage",
        keywords: "note save",
        action: { kind: "run", actionId: "add", payload: body },
      });
    }
  }
  const notes = loadNotes();
  for (let i = 0; i < notes.length; i += 1) {
    const note = notes[i];
    items.push({
      id: "scratch-notes:" + i,
      title: note,
      subtitle: "Copy note",
      keywords: "note",
      action: { kind: "copy", text: note },
    });
  }
  if (notes.length > 0) {
    items.push({
      id: "scratch-notes:clear",
      title: "Clear all scratch notes",
      subtitle: notes.length + " saved",
      keywords: "note clear",
      action: { kind: "run", actionId: "clear", payload: "" },
    });
  }
  return items;
}

splatter_mode === "action" ? runAction() : runQuery()
