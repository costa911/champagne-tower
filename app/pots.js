// Champagne Tower: the pots screen.
// Reads drawers, pots and live balances, then draws them.
// The only thing it changes is targets; interest.js adds missing interest first.
(function () {
  "use strict";
  const $ = (id) => document.getElementById(id);

  let openDrawer = null; // which drawer is open
  let editing = false;   // true while the target form is open
  let latest = 0;        // so a slow, old answer can't overwrite a newer one

  const eur = (n) => (n < 0 ? "−€" : "€") +
    Math.abs(n).toLocaleString("en-GB", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  const short = (n) => eur(n).replace(/\.00$/, "");
  const sum = (list, f) => Math.round(list.reduce((t, x) => t + f(x), 0) * 100) / 100;

  // Build an element. Text goes in as text, never as HTML.
  function el(tag, className, ...children) {
    const e = document.createElement(tag);
    if (className) e.className = className;
    e.append(...children);
    return e;
  }

  function message(text) {
    $("pots-message").textContent = text || "";
    $("pots-message").hidden = !text;
  }

  // ---- 1. Fetch ---------------------------------------------------------
  // RLS filters every one of these to your own household.
  async function fetchDrawers(db) {
    const answers = await Promise.all([
      db.from("drawers").select("id, name, shares_balance, target_amount").order("sort_order"),
      db.from("pots")
        .select("id, name, drawer_id, target_amount, pot_settings(monthly_need, cap_amount)")
        .eq("held_in", "savings")               // liquid and outside money isn't tracked here
        .is("retired_at", null)
        .is("pot_settings.valid_to", null),     // current settings only
      db.from("pot_balances").select("pot_id, balance"),
      db.from("spending_by_month").select("pot_id, spent").gte("month", new Date().getFullYear() + "-01-01")
    ]);
    const failed = answers.find((a) => a.error);
    if (failed) throw failed.error;

    const [drawers, pots, balances, spending] = answers.map((a) => a.data);
    const balanceOf = new Map(balances.map((b) => [b.pot_id, Number(b.balance)]));
    const spentIn = new Map();
    for (const s of spending) spentIn.set(s.pot_id, (spentIn.get(s.pot_id) || 0) + Number(s.spent));
    const all = pots.map((p) => {
      const now = p.pot_settings[0] || {};
      return {
        id: p.id,
        name: p.name,
        target: p.target_amount == null ? null : Number(p.target_amount),
        drawer: p.drawer_id,
        balance: balanceOf.get(p.id) || 0,
        spent: spentIn.get(p.id) || 0,
        need: Number(now.monthly_need || 0),
        cap: now.cap_amount == null ? null : Number(now.cap_amount)
      };
    });

    const list = drawers.map((d) => ({
      id: d.id,
      name: d.name,
      target: d.target_amount == null ? null : Number(d.target_amount),
      shared: d.shares_balance,
      pots: all.filter((p) => p.drawer === d.id)
    }));
    const loose = all.filter((p) => !p.drawer); // a pot nobody has filed yet still counts
    if (loose.length) list.push({ id: null, name: "Not in a drawer", target: null, shared: false, pots: loose });

    for (const d of list) {
      d.balance = sum(d.pots, (p) => p.balance);
      d.need = sum(d.pots, (p) => p.need);
      const capped = d.pots.find((p) => p.cap != null);
      d.cap = d.shared && capped ? capped.cap : null;
      d.pots.sort((a, b) => b.balance - a.balance || b.need - a.need || a.name.localeCompare(b.name));
    }
    return list.filter((d) => d.pots.length && !(d.name === "Unassigned" && d.balance === 0));
  }

  // The month being budgeted: today's, or a later one that's already been poured.
  async function budgetMonth(db) {
    const { data, error } = await db.from("history")
      .select("for_month").eq("kind", "pour").is("removed_at", null).order("for_month", { ascending: false }).limit(1);
    if (error) throw error;
    const now = new Date();
    let month = new Date(now.getFullYear(), now.getMonth(), 1);
    if (data.length) {
      const [y, m] = data[0].for_month.split("-").map(Number);
      const poured = new Date(y, m - 1, 1);
      if (poured > month) month = poured;
    }
    return month.toLocaleDateString("en-GB", { month: "long", year: "numeric" });
  }

  // ---- 2. Draw ----------------------------------------------------------
  const percent = (item) => Math.round(100 * item.balance / item.target);

  // One glass per drawer. Full = target reached. No target = drawn full if it holds money.
  function glass(d, onTap) {
    const level = d.target ? Math.max(0, Math.min(1, d.balance / d.target)) : (d.balance > 0 ? 1 : 0);
    const h = 34 * level;
    const picture = el("span");
    picture.innerHTML = // numbers only, so safe as HTML
      `<svg aria-hidden="true" width="70" height="55" viewBox="0 0 84 66" fill="none">
        <rect x="0" y="${38 - h}" width="84" height="${h}" fill="#E3BE62"/>
        <path d="M0 0H84V66H0ZM6 4C7 28 22 38 42 38C62 38 77 28 78 4Z" fill="#FFF" fill-rule="evenodd"/>
        <path d="M6 4H78C77 28 62 38 42 38C22 38 7 28 6 4ZM42 38V61M25 63H59" stroke="#1A1714" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>
      </svg>`;
    const button = el("button", "glass", picture, el("span", "label", d.name),
      el("b", "money", eur(d.balance)),
      el("span", "small", d.target ? percent(d) + "% of " + short(d.target) : "No target"));
    button.type = "button";
    button.addEventListener("click", onTap);
    return button;
  }

  function potRow(p) {
    const name = el("span", "", p.name);
    const notes = [];
    if (p.target) notes.push(percent(p) + "% of " + short(p.target));
    if (p.cap) notes.push("stops at " + short(p.cap));
    if (notes.length) name.append(" ", el("span", "small", notes.join(", ")));
    return el("div", "row", name, el("span", "money", eur(p.balance)));
  }

  // Inside a shared drawer, pots show what they cost or have spent, not a balance.
  function sharedRow(p) {
    const facts = [];
    if (p.need) facts.push(short(p.need) + " a month");
    if (p.spent > 0) facts.push(eur(p.spent) + " spent this year");
    return el("div", "row", el("span", "", p.name), el("span", "money small", facts.join(" · ")));
  }

  // ---- Changing targets ---------------------------------------------------
  function targetField(item, label) {
    const input = el("input");
    input.type = "number";
    input.min = "1";
    input.step = "0.01";
    input.inputMode = "decimal";
    input.placeholder = "No target";
    if (item.target) input.value = item.target;
    return { item, input, field: el("label", "row edit", el("span", "", label), input) };
  }

  async function save(db, table, item, target) {
    const { data, error } = await db.from(table)
      .update({ target_amount: target }).eq("id", item.id).select("id");
    if (error) throw error;
    if (data.length !== 1) throw new Error("No row was changed for " + item.name);
  }

  function targetForm(db, d, redraw) {
    const whole = targetField(d, "Whole drawer");
    const each = d.shared ? [] : d.pots.map((p) => targetField(p, p.name));
    const problem = el("p", "message");
    problem.setAttribute("role", "alert");
    problem.hidden = true;
    const saveButton = el("button", "", "Save targets");
    const cancel = el("button", "quiet", "Cancel");
    cancel.type = "button";
    cancel.addEventListener("click", () => { editing = false; redraw(d.name); });

    const form = el("form", "inside", el("p", "small", "Leave a box empty for no target."),
      whole.field, ...each.map((x) => x.field), problem, el("div", "buttons", saveButton, cancel));
    form.addEventListener("submit", async (event) => {
      event.preventDefault();
      saveButton.disabled = true;
      problem.hidden = true;
      const changes = [[whole, "drawers"], ...each.map((x) => [x, "pots"])]
        .map(([x, table]) => ({ table, item: x.item, to: x.input.value === "" ? null : Number(x.input.value) }))
        .filter((c) => c.to !== c.item.target);
      try {
        await Promise.all(changes.map((c) => save(db, c.table, c.item, c.to)));
        editing = false;
        await load(db);
      } catch (error) {
        console.error(error);
        problem.textContent = "Couldn't save. Check your internet and try again.";
        problem.hidden = false;
        saveButton.disabled = false;
      }
    });
    return form;
  }

  function drawerBlock(db, d, redraw) {
    const open = openDrawer === d.name;
    const sign = el("span", "sign", open ? "−" : "+");
    sign.setAttribute("aria-hidden", "true");
    const button = el("button", "", sign, el("span", "name", d.name), el("span", "money", eur(d.balance)));
    button.type = "button";
    button.setAttribute("aria-expanded", String(open));
    button.addEventListener("click", () => {
      openDrawer = open ? null : d.name;
      editing = false;
      redraw(d.name);
    });

    const block = el("div", "drawer", button);
    if (open && editing) {
      block.append(targetForm(db, d, redraw));
    } else if (open) {
      const inside = el("div", "inside");
      const facts = [d.target ? percent(d) + "% of " + short(d.target) + " target" : "No target"];
      if (d.shared) facts.push("one shared balance");
      const line = el("div", "row middle", el("span", "small", facts.join(" · ")));
      if (d.id) {
        const change = el("button", "link", d.shared ? "Edit target" : "Edit targets");
        change.type = "button";
        change.addEventListener("click", () => {
          editing = true;
          redraw();
          document.querySelector("#drawers form input").focus();
        });
        line.append(change);
      }
      inside.append(line);
      if (d.shared) inside.append(...d.pots.filter((p) => !p.name.endsWith(" fund")).map(sharedRow));
      else inside.append(...d.pots.map(potRow));
      block.append(inside);
    }
    return block;
  }

  // While transfers are pending, lead with what the bank shows, so the two always match.
  function drawTotal(total, toMove) {
    const waiting = toMove !== 0;
    $("total-label").textContent = waiting ? "In savings now" : "In all pots";
    $("total").textContent = eur(Math.round((total - toMove) * 100) / 100);
    $("go-transfers").hidden = !waiting;
    $("go-transfers").replaceChildren(...(!waiting ? [] : [
      el("b", "", toMove > 0 ? eur(toMove) + " still to move" : eur(-toMove) + " moved too much"),
      el("span", "small", (toMove > 0 ? "Your pots add up to " + eur(total) + " once it's there. " : "") + "Tap to confirm a transfer.")]));
  }

  function draw(db, drawers, toMove) {
    drawTotal(sum(drawers, (d) => d.balance), toMove);

    const redraw = (focusOn) => {
      const blocks = drawers.map((d) => drawerBlock(db, d, redraw));
      $("drawers").replaceChildren(...blocks);
      const i = drawers.findIndex((d) => d.name === focusOn);
      if (i >= 0) blocks[i].querySelector("button").focus({ preventScroll: true });
      return blocks[i];
    };
    redraw();
    $("drawers-section").hidden = !drawers.length;

    // Tap a glass: open its drawer and bring it into view.
    $("glasses").replaceChildren(...drawers.map((d) => glass(d, () => {
      openDrawer = d.name;
      editing = false;
      redraw(d.name).scrollIntoView({ block: "start" });
    })));
    $("glasses-section").hidden = !drawers.length;
  }

  // ---- 3. What app.js uses ----------------------------------------------
  function clear() {
    latest += 1;
    openDrawer = null;
    editing = false;
    $("total").textContent = "…";
    $("total-label").textContent = "In all pots";
    $("go-transfers").hidden = true;
    $("go-transfers").replaceChildren();
    $("glasses").replaceChildren();
    $("drawers").replaceChildren();
    $("glasses-section").hidden = $("drawers-section").hidden = true;
    message("");
  }

  async function load(db) {
    if (editing) return; // don't wipe a half-typed target
    const mine = (latest += 1);
    try {
      await window.Interest.add(db); // fill in any missing days first
      const [drawers, month, bank] = await Promise.all([fetchDrawers(db), budgetMonth(db), window.Transfers.status(db)]);
      if (mine !== latest) return;
      document.querySelectorAll("[data-month]").forEach((e) => { e.textContent = month; });
      message(drawers.length ? "" : "No pots yet for this login.");
      draw(db, drawers, bank.toMove);
    } catch (error) {
      if (mine !== latest) return;
      console.error(error);
      message("Couldn't load the latest balances. Check your internet and refresh.");
    }
  }

  window.Pots = { load, clear, fetchDrawers };
})();
