// Champagne Tower: the payday pour.
// Salary in, preview, then pour. The database does the maths (preview_pour),
// so the preview and the real pour can never disagree.
(function () {
  "use strict";
  const $ = (id) => document.getElementById(id);
  const eur = (n) => "€" + Number(n).toLocaleString("en-GB", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  const sum = (list) => Math.round(list.reduce((t, x) => t + Number(x.gets), 0) * 100) / 100;

  let db = null;
  let plan = null; // the previewed pour, waiting for a yes

  function el(tag, className, ...children) {
    const e = document.createElement(tag);
    if (className) e.className = className;
    e.append(...children);
    return e;
  }
  function message(text) {
    $("pour-message").textContent = text || "";
    $("pour-message").hidden = !text;
  }
  function step(name) {
    for (const s of ["form", "preview", "done"]) $("pour-" + s).hidden = s !== name;
    window.scrollTo(0, 0);
  }

  // ---- Dates ------------------------------------------------------------
  const pad = (n) => String(n).padStart(2, "0");
  const iso = (d) => d.getFullYear() + "-" + pad(d.getMonth() + 1) + "-" + pad(d.getDate());
  const monthName = (text) => {
    const [y, m] = text.split("-").map(Number);
    return new Date(y, m - 1, 1).toLocaleDateString("en-GB", { month: "long", year: "numeric" });
  };
  // Money received from the 25th onwards is for next month.
  function suggestMonth() {
    if (!$("received").value) return;
    const [y, m, day] = $("received").value.split("-").map(Number);
    const months = [0, 1].map((i) => iso(new Date(y, m - 1 + i, 1)));
    $("for-month").replaceChildren(...months.map((x) => new Option(monthName(x), x)));
    $("for-month").value = months[day >= 25 ? 1 : 0];
  }

  function toCents(input) {
    return input.value === "" ? 0 : Math.round(Number(input.value) * 100);
  }

  // ---- 1. Open ----------------------------------------------------------
  function open(client, again) {
    db = client;
    plan = null;
    message("");
    $("pour-form").reset();
    $("received").value = iso(new Date());
    suggestMonth();
    if (again) { // re-entering a pour that was just removed
      const salaries = (again.note || "").match(/[\d,]+\.\d\d/g) || [again.amount];
      const boxes = [$("salary-1"), $("salary-2")];
      salaries.slice(0, 2).forEach((s, i) => { boxes[i].value = String(s).replace(/,/g, ""); });
      $("received").value = again.happened_on;
      suggestMonth();
      $("for-month").value = again.for_month;
    }
    step("form");
    $("salary-1").focus();
  }

  // ---- 2. Preview: nothing is saved here ----------------------------------
  async function preview() {
    const one = toCents($("salary-1")), two = toCents($("salary-2"));
    const amount = (one + two) / 100;
    const month = $("for-month").value;

    const home = await db.from("households").select("id").limit(1).single();
    if (home.error) throw home.error;
    const [shares, before] = await Promise.all([
      db.rpc("preview_pour", { p_household_id: home.data.id, p_amount: amount, p_month: month }),
      db.from("history").select("amount").eq("kind", "pour").eq("for_month", month).is("removed_at", null)
    ]);
    if (shares.error) throw shares.error;
    if (before.error) throw before.error;

    plan = {
      household: home.data.id, amount, month,
      received: $("received").value,
      note: two ? "Salaries: " + eur(one / 100) + " + " + eur(two / 100) : null,
      key: "pour-" + crypto.randomUUID(), // made once per preview, so a double tap can't pour twice
      rows: shares.data
    };
    drawPreview(before.data.reduce((t, p) => t + Number(p.amount), 0));
    step("preview");
  }

  function fact(label, value, strong) {
    return el("div", "row", el("span", "", label), el(strong ? "b" : "span", "money", value));
  }

  function drawPreview(already) {
    const { rows, amount, month } = plan;
    const held = (where) => rows.filter((r) => r.held_in === where);

    $("preview-title").textContent = monthName(month);
    $("preview-again").hidden = !already;
    $("preview-again").textContent = already
      ? monthName(month) + " already had " + eur(already) + " poured. This would be added on top." : "";
    $("preview-facts").replaceChildren(
      fact("Pouring", eur(amount), true),
      fact("Move to savings", eur(sum(held("savings")))),
      fact("Keep for day-to-day", eur(sum(held("liquid")))),
      fact("Bills paid elsewhere", eur(sum(held("outside")))));

    // Group by drawer, in the same order as the pots screen
    const drawers = new Map();
    for (const r of rows) {
      const name = r.drawer_name || "Not in a drawer";
      if (!drawers.has(name)) drawers.set(name, []);
      drawers.get(name).push(r);
    }
    const blocks = [];
    for (const [name, pots] of drawers) {
      const lines = [];
      for (const p of pots) {
        const gets = Number(p.gets), left = Number(p.need) - Number(p.already);
        const label = el("span", "", p.pot_name);
        let why = "";
        if (left > 0 && gets === 0) why = "takes nothing this time";
        else if (left > gets) why = "needs " + eur(left);
        else if (gets > Math.max(0, left)) why = "includes " + eur(gets - Math.max(0, left)) + " left over";
        if (why) label.append(" ", el("span", "small", why));
        if (gets > 0 || why) lines.push(el("div", "row", label, el("span", "money", eur(gets))));
      }
      if (lines.length) {
        blocks.push(el("div", "drawer share",
          el("div", "row head", el("span", "", name), el("span", "money", eur(sum(pots)))), ...lines));
      }
    }
    $("preview-shares").replaceChildren(...blocks);
  }

  // ---- 3. Pour: all of it, or none of it ----------------------------------
  async function pour() {
    const expected = {};
    for (const r of plan.rows) if (Number(r.gets) > 0) expected[r.pot_id] = Number(r.gets);
    const household = plan.household;
    const { error } = await db.rpc("pour_payday", {
      p_household_id: plan.household, p_amount: plan.amount, p_received_on: plan.received,
      p_month: plan.month, p_key: plan.key, p_expected: expected, p_note: plan.note
    });
    if (error && error.message === "STALE_PREVIEW") {
      await preview();
      message("A balance changed since your preview. Here's the new one; nothing was poured yet.");
      return;
    }
    if (error) throw error;

    // Reuse the login screen's tower for the pour
    const tower = document.querySelector("#login-screen .brand svg").cloneNode(true);
    $("done-tower").replaceChildren(tower);
    $("done-title").textContent = monthName(plan.month) + " is poured";
    const toSavings = sum(plan.rows.filter((r) => r.held_in === "savings"));
    const bank = await db.from("households").select("transfer_limit").eq("id", household).single();
    const trips = window.Transfers.trips(toSavings, bank.data && bank.data.transfer_limit);
    $("done-move").textContent = eur(toSavings);
    $("done-trips").textContent = trips.length > 1
      ? "That's " + trips.length + " transfers: " + trips.map(eur).join(" + ") + ". Confirm each one as you make it."
      : "Confirm it here once you've made the transfer.";
    $("done-transfers").hidden = !toSavings;
    plan = null;
    step("done");
  }

  // Run a step with its button locked, and explain any failure
  async function busy(button, label, work, failure) {
    const text = button.textContent;
    message("");
    button.disabled = true;
    button.textContent = label;
    try {
      await work();
    } catch (error) {
      console.error(error);
      message(failure);
      window.scrollTo(0, 0);
    }
    button.disabled = false;
    button.textContent = text;
  }

  $("received").addEventListener("change", suggestMonth);
  $("pour-form").addEventListener("submit", (event) => {
    event.preventDefault();
    busy($("preview-button"), "Working it out…", preview,
      "Couldn't work out the preview. Nothing was saved. Check your internet and try again.");
  });
  $("pour-back").addEventListener("click", () => { message(""); step("form"); });
  $("pour-button").addEventListener("click", () => busy($("pour-button"), "Pouring…", pour,
    "Couldn't confirm the pour. Tap Pour again: it can't be poured twice."));

  function clear() { // leave no figures behind after logging out
    plan = null;
    $("pour-form").reset();
    for (const id of ["preview-facts", "preview-shares", "done-tower"]) $(id).replaceChildren();
    $("done-move").textContent = $("done-trips").textContent = $("preview-again").textContent = "";
    message("");
  }

  window.Pour = { open, clear };
})();
