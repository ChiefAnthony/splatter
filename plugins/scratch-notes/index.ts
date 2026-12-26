interface PluginFormField {
  key: string;
  label: string;
  kind?: string;
  placeholder?: string;
  defaultValue?: string;
  options?: string[];
  required?: boolean;
}

interface PluginAction {
  kind: "copy" | "open_url" | "run" | "toast" | "open_form";
  text?: string;
  url?: string;
  actionId?: string;
  payload?: string;
  message?: string;
  title?: string;
  submitLabel?: string;
  fields?: PluginFormField[];
}

interface PluginSecondaryAction {
  label: string;
  hint?: string;
  action: PluginAction;
}

interface PluginItem {
  id: string;
  title: string;
  subtitle?: string;
  keywords?: string;
  action: PluginAction;
  actions?: PluginSecondaryAction[];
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
  if (splatter_action_id === "add_form") {
    try {
      const data = JSON.parse(splatter_payload);
      const title = typeof data.title === "string" ? data.title.trim() : "";
      if (title.length === 0) return { kind: "toast", message: "Note cannot be empty" };
      const tag = typeof data.tag === "string" && data.tag.length > 0 ? "[" + data.tag + "] " : "";
      const prefix = data.urgent === true ? "! " : "";
      const line = prefix + tag + title;
      const notes = loadNotes();
      notes.unshift(line);
      saveNotes(notes.length > 50 ? notes.slice(0, 50) : notes);
      return { kind: "toast", message: "Saved note" };
    } catch (e) {
      return { kind: "toast", message: "Invalid form payload" };
    }
  }
  if (splatter_action_id === "delete") {
    const idx = parseInt(splatter_payload, 10);
    const notes = loadNotes();
    if (Number.isFinite(idx) && idx >= 0 && idx < notes.length) {
      const next: string[] = [];
      for (let i = 0; i < notes.length; i += 1) {
        if (i !== idx) next.push(notes[i]);
      }
      saveNotes(next);
      return { kind: "toast", message: "Deleted note" };
    }
    return { kind: "toast", message: "Note not found" };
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
  } else {
    items.push({
      id: "scratch-notes:new-form",
      title: "New structured note...",
      subtitle: "Open inline form with tag & urgency",
      keywords: "note form new",
      action: {
        kind: "open_form",
        title: "New Scratch Note",
        submitLabel: "save note",
        actionId: "add_form",
        fields: [
          { key: "title", label: "NOTE", kind: "text", placeholder: "Write your note...", required: true },
          { key: "tag", label: "TAG", kind: "select", options: ["work", "idea", "todo"], defaultValue: "work" },
          { key: "urgent", label: "MARK URGENT", kind: "toggle", defaultValue: "false" },
        ],
      },
    });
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
      actions: [
        { label: "delete note", hint: "⌘⌫", action: { kind: "run", actionId: "delete", payload: String(i) } },
      ],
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
