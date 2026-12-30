// Champagne Tower: every spend and pour, newest first, with Change and Remove.
// Nothing is deleted: Remove adds the opposite entry in the database.
(function () {
  "use strict";
  const $ = (id) => document.getElementById(id);
  const PAGE = 50;
  const eur = (n) => "€" + Number(n).toLocaleString("en-GB", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  const day = (text, format) => {
    const [y, m, d] = text.split("-").map(Number);
    return new Date(y, m - 1, d).toLocaleDateString("en-GB", format);
  };
  const month = (text) => day(text, { month: "long", year: "numeric" });

  let db = null, go = null; // go.changeSpend(row), go.pourAgain(row)
  let rows = [], openId = null, asking = null, shown = PAGE, latest = 0;

  function el(tag, className, ...children) {
    const e = document.createElement(tag);
    if (className) e.className = className;
    e.append(...children);
    return e;
  }
  function tap(text, className, action) {
    const b = el("button", className, text);
    b.type = "button";
    b.addEventListener("click", action);
    return b;
  }
  function message(text) {
    $("history-message").textContent = text || "";
    $("history-message").hidden = !text;
  }

  async function load(client, actions) {
    if (client) { db = client; go = actions; openId = asking = null; shown = PAGE; }
    const mine = (latest += 1);
    const { data, error } = await db.from("history").select("*")
      .order("happened_on", { ascending: false }).order("created_at", { ascending: false })
      .limit(shown + 1);
    if (mine !== latest) return;
    if (error) {
      console.error(error);
      message("Couldn't load your history. Check your internet and try again.");
      return;
    }
    message("");
    rows = data;
    draw();
  }

  function draw() {
    const blocks = [];
    let heading = "";
    for (const r of rows.slice(0, shown)) {
      const m = month(r.happened_on);
      if (m !== heading) { heading = m; blocks.push(el("h2", "", m)); }
      blocks.push(line(r));
    }
    $("history-list").replaceChildren(...blocks);
    $("history-empty").hidden = rows.length > 0;
    $("history-more").hidden = rows.length <= shown;
  }

  function line(r) {
    const spend = r.kind === "spend", open = openId === r.id;
    const title = spend ? r.pot_name : month(r.for_month) + " pour";
    const facts = [day(r.happened_on, { day: "numeric", month: "short" })];
    if (r.shop_name) facts.push(r.shop_name);
    if (r.removed_at) facts.push("removed");
    else if (r.changed) facts.push("changed");

    const button = tap("", "", () => { openId = open ? null : r.id; asking = null; draw(); });
    button.append(el("span", "what", el("span", "name", title), el("span", "small", facts.join(" · "))),
      el("span", "money", (spend ? "−" : "+") + eur(r.amount)));
    button.setAttribute("aria-expanded", String(open));
    const block = el("div", "drawer entry" + (r.removed_at ? " removed" : ""), button);
    if (open) block.append(asking === r.id ? question(r) : details(r));
    return block;
  }

  function details(r) {
    const inside = el("div", "inside");
    const add = (label, value) => value && inside.append(el("div", "row", el("span", "small", label), el("span", "", value)));
    add("Drawer", r.drawer_name);
    add("Moved to savings", r.to_savings && eur(r.to_savings));
    add("Note", r.note);
    add("Logged by", r.who);
    if (!r.removed_at) {
      inside.append(el("div", "buttons",
        tap("Change", "", () => {
          if (r.kind === "spend") go.changeSpend(r);
          else { asking = r.id; again = true; draw(); }
        }),
        tap("Remove", "quiet", () => { asking = r.id; again = false; draw(); })));
    }
    return inside;
  }

  // Ask before undoing. A pour is changed by removing it and pouring again.
  let again = false;
  function question(r) {
    const text = r.kind === "spend"
      ? eur(r.amount) + " goes back into " + r.pot_name + "."
      : "All of this pour comes back out of your pots" + (again ? ", and you can enter it again." : ".") +
        " If you've already moved " + eur(r.to_savings || 0) + " into savings, remember that when you adjust.";
    const yes = tap(again ? "Re-enter it" : "Yes, remove", "", async () => {
      const label = yes.textContent;
      yes.disabled = true;
      yes.textContent = "Removing…";
      const { error } = r.kind === "spend"
        ? await db.rpc("remove_spend", { p_entry_id: r.id })
        : await db.rpc("remove_pour", { p_pour_id: r.id });
      if (error) {
        console.error(error);
        yes.disabled = false;
        yes.textContent = label;
        message("Couldn't confirm that. Try again: it can't be removed twice.");
        window.scrollTo(0, 0);
        return;
      }
      asking = openId = null;
      if (again && r.kind === "pour") go.pourAgain(r);
      else await load();
    });
    return el("div", "inside", el("p", "", text),
      el("div", "buttons", yes, tap("Keep it", "quiet", () => { asking = null; draw(); })));
  }

  $("history-more").addEventListener("click", () => { shown += PAGE; load(); });

  function clear() {
    latest += 1;
    rows = [];
    openId = asking = null;
    $("history-list").replaceChildren();
    message("");
  }

  window.SpendHistory = { load, clear };
})();
