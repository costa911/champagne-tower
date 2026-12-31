// Champagne Tower: confirm each bank transfer into savings, one at a time.
// The bank caps each transfer, so a pour can take several trips.
//   in the account = in the pots - still to move
(function () {
  "use strict";
  const $ = (id) => document.getElementById(id);
  const eur = (n) => (n < 0 ? "−€" : "€") +
    Math.abs(n).toLocaleString("en-GB", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  const pad = (n) => String(n).padStart(2, "0");
  const today = () => {
    const d = new Date();
    return d.getFullYear() + "-" + pad(d.getMonth() + 1) + "-" + pad(d.getDate());
  };
  const day = (text) => {
    const [y, m, d] = text.split("-").map(Number);
    return new Date(y, m - 1, d).toLocaleDateString("en-GB", { day: "numeric", month: "short", year: "numeric" });
  };

  let db = null, now = null, latest = 0;
  let key = "";       // made once per trip, so a double tap can't confirm twice
  let asking = null;  // the transfer waiting for "Yes, undo"
  let list = [];

  function el(tag, className, ...children) {
    const e = document.createElement(tag);
    if (className) e.className = className;
    e.append(...children);
    return e;
  }
  function message(text) {
    $("transfers-message").textContent = text || "";
    $("transfers-message").hidden = !text;
    if (text) window.scrollTo(0, 0);
  }

  // 2,675.52 with a limit of 1,200 = [1200, 1200, 275.52]. Whole cents, so nothing drifts.
  function trips(amount, limit) {
    let left = Math.round(amount * 100);
    const most = limit ? Math.round(limit * 100) : left;
    const out = [];
    while (left > 0 && out.length < 100) { out.push(Math.min(left, most) / 100); left -= Math.min(left, most); }
    return out;
  }

  // The household's numbers: { inPots, toMove, inAccount, limit }
  async function status(client) {
    const { data, error } = await client.from("savings_status").select("*").limit(1).single();
    if (error) throw error;
    return {
      home: data.household_id, inPots: Number(data.in_pots), toMove: Number(data.to_move),
      inAccount: Number(data.in_account), limit: data.transfer_limit == null ? null : Number(data.transfer_limit)
    };
  }

  async function open(client) {
    db = client;
    asking = null;
    message("");
    $("transfer-form").reset();
    await load();
  }

  async function load() {
    const mine = (latest += 1);
    try {
      const [s, moves] = await Promise.all([
        status(db),
        db.from("bank_transfers").select("id, amount, moved_on, reverses_id")
          .order("moved_on", { ascending: false }).order("created_at", { ascending: false }).limit(60)
      ]);
      if (moves.error) throw moves.error;
      if (mine !== latest) return;
      now = s;
      const undone = new Set(moves.data.map((t) => t.reverses_id).filter(Boolean));
      list = moves.data.filter((t) => !t.reverses_id && !undone.has(t.id));
      key = "transfer-" + crypto.randomUUID();
      draw();
    } catch (error) {
      if (mine !== latest) return;
      console.error(error);
      message("Couldn't load your transfers. Check your internet and try again.");
    }
  }

  function fact(label, value, strong) {
    return el("div", "row", el("span", "", label), el(strong ? "b" : "span", "money", value));
  }

  function draw() {
    const plan = trips(now.toMove, now.limit);
    $("transfer-facts").replaceChildren(
      fact("In your savings account now", eur(now.inAccount), true),
      fact(now.toMove < 0 ? "Moved too much" : "Still to move", eur(Math.abs(now.toMove))),
      fact("In all pots", eur(now.inPots)));
    $("transfer-form").hidden = !plan.length;
    $("transfer-done").hidden = plan.length > 0;
    $("transfer-done").textContent = plan.length ? "" : now.toMove < 0
      ? "You've confirmed " + eur(-now.toMove) + " more than you've poured. Undo a transfer, or pour the salary it belongs to."
      : "Everything you've poured is in your savings account.";
    if (plan.length) {
      $("transfer-title").textContent = plan.length === 1 ? "Last transfer" : "Next transfer";
      $("transfer-amount").value = plan[0].toFixed(2);
      $("transfer-amount").max = now.toMove.toFixed(2);
      $("transfer-date").value = $("transfer-date").value || today();
      $("transfer-date").max = today();
      $("transfer-next").textContent = plan.length > 1 ? "After this one: " + plan.slice(1).map(eur).join(", then ") + "." : "";
    }
    $("transfer-limit").value = now.limit == null ? "" : now.limit;
    $("transfer-list-title").hidden = !list.length;
    $("transfer-list").replaceChildren(...list.map(line));
  }

  function tap(text, className, action) {
    const b = el("button", className, text);
    b.type = "button";
    b.addEventListener("click", action);
    return b;
  }

  function line(t) {
    const block = el("div", "drawer moved", el("div", "row middle",
      el("span", "what", el("span", "money name", "✓ " + eur(Number(t.amount))), el("span", "small", day(t.moved_on))),
      asking === t.id ? "" : tap("Undo", "link", () => { asking = t.id; draw(); })));
    if (asking === t.id) {
      const yes = tap("Yes, undo", "", () => busy(yes, "Undoing…", async () => {
        const { error } = await db.rpc("undo_transfer", { p_transfer_id: t.id });
        if (error) throw error;
        asking = null;
        await load();
      }));
      block.append(el("p", "small", "This only changes the app. It doesn't move money back in your bank."),
        el("div", "buttons", yes, tap("Keep it", "quiet", () => { asking = null; draw(); })));
    }
    return block;
  }

  async function busy(button, label, work) {
    const text = button.textContent;
    message("");
    button.disabled = true;
    button.textContent = label;
    try {
      await work();
    } catch (error) {
      console.error(error);
      message(error.message === "TOO_MUCH"
        ? "That's more than is left to move. Someone may have just confirmed one: check the list below."
        : "Couldn't confirm that. Try again: it can't be counted twice.");
      if (error.message === "TOO_MUCH") { const keep = $("transfers-message").textContent; await load(); message(keep); }
    }
    button.disabled = false;
    button.textContent = text;
  }

  $("transfer-form").addEventListener("submit", (event) => {
    event.preventDefault();
    busy($("transfer-button"), "Saving…", async () => {
      const { error } = await db.rpc("confirm_transfer", {
        p_household_id: now.home, p_amount: Math.round(Number($("transfer-amount").value) * 100) / 100,
        p_moved_on: $("transfer-date").value, p_key: key
      });
      if (error) throw error;
      await load();
    });
  });

  $("limit-form").addEventListener("submit", (event) => {
    event.preventDefault();
    busy($("limit-button"), "Saving…", async () => {
      const value = $("transfer-limit").value;
      const { data, error } = await db.from("households")
        .update({ transfer_limit: value === "" ? null : Number(value) }).eq("id", now.home).select("id");
      if (error) throw error;
      if (data.length !== 1) throw new Error("The limit wasn't changed.");
      await load();
    });
  });

  function clear() {
    latest += 1;
    now = asking = null;
    list = [];
    $("transfer-form").reset();
    $("limit-form").reset();
    for (const id of ["transfer-facts", "transfer-list"]) $(id).replaceChildren();
    $("transfer-next").textContent = $("transfer-done").textContent = "";
    message("");
  }

  window.Transfers = { open, clear, status, trips };
})();
