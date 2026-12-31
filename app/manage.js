// Champagne Tower: add, change and close pots, and move money between them.
(function () {
  "use strict";
  const $ = (id) => document.getElementById(id);
  const eur = (n) => (n < 0 ? "−€" : "€") +
    Math.abs(n).toLocaleString("en-GB", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  const NEW = "+new"; // the "New drawer…" choice

  let db = null, home = null;
  let pots = [], drawers = [];
  let current = null; // the pot being changed, or null for a new one

  function el(tag, className, ...children) {
    const e = document.createElement(tag);
    if (className) e.className = className;
    e.append(...children);
    return e;
  }
  function message(text) {
    $("manage-message").textContent = text || "";
    $("manage-message").hidden = !text;
    if (text) window.scrollTo(0, 0);
  }
  function step(name) {
    for (const s of ["list", "form", "close", "move"]) $("manage-" + s).hidden = s !== name;
    window.scrollTo(0, 0);
  }

  function explain(error) {
    console.error(error);
    const m = error.message || "";
    if (m === "NAME_TAKEN") return "Another pot already has that name. Choose a different one.";
    if (m === "NOT_ENOUGH") return "That pot doesn't hold that much. Choose a smaller amount.";
    if (m === "POT_NOT_EMPTY") return "This pot isn't empty, so it can't move there. Change the drawer back, or empty the pot first.";
    if (m.includes("has to stay open")) return m;
    return "Couldn't save. Check your internet and try again.";
  }

  // ---- The list ---------------------------------------------------------
  async function open(client) {
    db = client;
    current = null;
    message("");
    step("list");
    await load();
  }

  async function load() {
    const answers = await Promise.all([
      db.from("households").select("id").limit(1).single(),
      db.from("drawers").select("id, name, shares_balance").order("sort_order"),
      db.from("pots").select("id, name, drawer_id, held_in, is_overflow, pot_settings(band, monthly_need, cap_amount)")
        .is("retired_at", null).is("pot_settings.valid_to", null).order("name"),
      db.from("pot_balances").select("pot_id, balance")
    ]);
    const failed = answers.find((a) => a.error);
    if (failed) { console.error(failed.error); message("Couldn't load your pots. Check your internet and try again."); return; }
    home = answers[0].data.id;
    drawers = answers[1].data;
    const balance = new Map(answers[3].data.map((b) => [b.pot_id, Number(b.balance)]));
    pots = answers[2].data.map((p) => {
      const s = p.pot_settings[0] || {};
      const drawer = drawers.find((d) => d.id === p.drawer_id);
      return {
        id: p.id, name: p.name, drawer: drawer ? drawer.name : "Not in a drawer", heldIn: p.held_in,
        overflow: p.is_overflow, shared: Boolean(drawer && drawer.shares_balance),
        band: s.band || "Wish", need: Number(s.monthly_need || 0),
        cap: s.cap_amount == null ? null : Number(s.cap_amount), balance: balance.get(p.id) || 0
      };
    });
    // The pot that holds a shared drawer's money, such as "Kids fund"
    for (const p of pots) p.fund = p.shared && p.name.endsWith(" fund");
    draw();
  }

  function draw() {
    $("manage-total").textContent = eur(Math.round(pots.reduce((t, p) => t + p.need, 0) * 100) / 100);
    const names = [...drawers.map((d) => d.name), "Not in a drawer"];
    $("manage-pots").replaceChildren(...names.flatMap((name) => {
      const inside = pots.filter((p) => p.drawer === name);
      if (!inside.length) return [];
      return [el("h2", "", name), ...inside.map((p) => {
        const button = el("button", "", el("span", "name", p.name),
          el("span", "small", p.need ? eur(p.need) + " a month" : "no monthly amount"));
        button.type = "button";
        button.addEventListener("click", () => form(p));
        return el("div", "drawer", button);
      })];
    }));
  }

  // ---- Add or change -----------------------------------------------------
  function form(pot) {
    current = pot || null;
    message("");
    $("pot-form").reset();
    $("pot-title").textContent = pot ? pot.name : "Add a pot";
    $("pot-drawer").replaceChildren(...drawers.map((d) => new Option(d.name, d.name)), new Option("New drawer…", NEW));
    if (pot) {
      $("pot-name").value = pot.name;
      if (drawers.some((d) => d.name === pot.drawer)) $("pot-drawer").value = pot.drawer;
      $("pot-need").value = pot.need;
      $("pot-cap").value = pot.cap == null ? "" : pot.cap;
      $("pot-band").value = pot.band;
      $("pot-held").value = pot.heldIn;
    }
    // The shared-money pot keeps its name and drawer: the app relies on them
    $("pot-name").disabled = $("pot-drawer").disabled = Boolean(pot && pot.fund);
    $("held-field").hidden = Boolean(pot); // chosen once, when the pot is made
    $("close-pot").hidden = !pot || pot.fund || pot.overflow;
    showNewDrawer();
    step("form");
  }

  function showNewDrawer() {
    const wanted = $("pot-drawer").value === NEW;
    $("new-drawer-field").hidden = !wanted;
    $("new-drawer").required = wanted;
  }

  async function savePot() {
    const drawer = $("pot-drawer").value === NEW ? $("new-drawer").value : $("pot-drawer").value;
    const { error } = await db.rpc("save_pot", {
      p_household_id: home, p_pot_id: current ? current.id : null, p_name: $("pot-name").value,
      p_drawer: drawer, p_band: $("pot-band").value, p_need: Number($("pot-need").value || 0),
      p_cap: $("pot-cap").value === "" ? null : Number($("pot-cap").value),
      p_held_in: current ? current.heldIn : $("pot-held").value
    });
    if (error) throw error;
    await open(db);
  }

  // ---- Close --------------------------------------------------------------
  function askClose() {
    const p = current, hasMoney = p.heldIn === "savings" && p.balance !== 0;
    message("");
    $("close-title").textContent = "Close " + p.name + "?";
    $("close-text").textContent = "It disappears from your tower and takes no more money. Past spends stay in History." +
      (!hasMoney ? "" : p.balance > 0 ? " It still holds " + eur(p.balance) + ", so choose where that goes."
        : " It's " + eur(-p.balance) + " overspent, so choose which pot covers that.");
    $("move-field").hidden = !hasMoney;
    const others = pots.filter((x) => x.heldIn === "savings" && x.id !== p.id);
    $("move-to").replaceChildren(new Option("Choose a pot", ""), ...others.map((x) => new Option(x.name, x.id)));
    const fund = p.shared && others.find((x) => x.fund && x.drawer === p.drawer);
    if (fund) $("move-to").value = fund.id; // a shared pot's money stays in its drawer
    $("move-to").required = hasMoney;
    step("close");
  }

  async function closePot() {
    const { error } = await db.rpc("close_pot", { p_pot_id: current.id, p_move_to: $("move-to").value || null });
    if (error) throw error;
    await open(db);
  }

  // ---- Move money between pots --------------------------------------------
  let moveKey = ""; // made once per form, so a double tap can't move it twice
  let places = new Map(); // pot id -> { name, balance }; a shared drawer counts as one place

  function openMove() {
    message("");
    moveKey = crypto.randomUUID();
    $("manage-move").reset();
    places = new Map();
    for (const p of pots.filter((x) => x.heldIn === "savings")) {
      if (!p.shared) places.set(p.id, { name: p.name, balance: p.balance });
      else if (p.fund) {
        const all = pots.filter((x) => x.heldIn === "savings" && x.drawer === p.drawer);
        places.set(p.id, { name: p.drawer, balance: Math.round(all.reduce((t, x) => t + x.balance, 0) * 100) / 100 });
      }
    }
    const sorted = [...places].sort((a, b) => a[1].name.localeCompare(b[1].name));
    for (const id of ["move-from", "move-into"]) {
      $(id).replaceChildren(new Option("Choose a pot", ""), ...sorted.map(([pot, x]) => new Option(x.name + " (" + eur(x.balance) + ")", pot)));
    }
    showMove();
    step("move");
  }

  function showMove() {
    const from = places.get($("move-from").value), to = places.get($("move-into").value);
    const amount = Number($("move-amount").value);
    const change = (x, by) => x.name + ": " + eur(x.balance) + " → " + eur(Math.round((x.balance + by) * 100) / 100);
    $("move-after").replaceChildren(...(from && to && from !== to && amount > 0
      ? [change(from, -amount), document.createElement("br"), change(to, amount)] : []));
  }

  async function moveMoney() {
    if ($("move-from").value === $("move-into").value) { message("Choose two different pots."); return; }
    const d = new Date(), pad = (n) => String(n).padStart(2, "0");
    const { error } = await db.rpc("move_money", {
      p_household_id: home, p_from: $("move-from").value, p_to: $("move-into").value,
      p_amount: Math.round(Number($("move-amount").value) * 100) / 100,
      p_date: d.getFullYear() + "-" + pad(d.getMonth() + 1) + "-" + pad(d.getDate()), p_key: moveKey
    });
    if (error) throw error;
    await open(db);
  }

  async function busy(button, label, work) {
    const text = button.textContent;
    message("");
    button.disabled = true;
    button.textContent = label;
    try { await work(); } catch (error) { message(explain(error)); }
    button.disabled = false;
    button.textContent = text;
  }

  $("add-pot").addEventListener("click", () => form(null));
  $("open-move").addEventListener("click", openMove);
  $("move-no").addEventListener("click", () => { message(""); step("list"); });
  for (const id of ["move-from", "move-into", "move-amount"]) $(id).addEventListener("input", showMove);
  $("manage-move").addEventListener("submit", (event) => { event.preventDefault(); busy($("move-yes"), "Moving…", moveMoney); });
  $("pot-drawer").addEventListener("change", showNewDrawer);
  $("pot-form").addEventListener("submit", (event) => { event.preventDefault(); busy($("save-pot"), "Saving…", savePot); });
  $("pot-back").addEventListener("click", () => { message(""); step("list"); });
  $("close-pot").addEventListener("click", askClose);
  $("manage-close").addEventListener("submit", (event) => { event.preventDefault(); busy($("close-yes"), "Closing…", closePot); });
  $("close-no").addEventListener("click", () => { message(""); step("form"); });

  function clear() {
    pots = []; drawers = []; current = home = null;
    $("pot-form").reset();
    $("manage-pots").replaceChildren();
    for (const id of ["manage-total", "pot-title", "close-title", "close-text"]) $(id).textContent = "";
    for (const id of ["move-to", "move-from", "move-into", "move-after"]) $(id).replaceChildren();
    places = new Map();
    $("manage-move").reset();
    message("");
  }

  window.Manage = { open, clear };
})();
