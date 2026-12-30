// Champagne Tower: log a spend, or change one that's already logged.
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

  let db = null, done = null;
  let old = null;        // the spend being changed, or null for a new one
  let key = "";          // made once per form, so a double tap can't log twice
  let options = new Map(); // pot id -> { name, balance } (the drawer's, if it's shared)

  function message(text) {
    $("spend-message").textContent = text || "";
    $("spend-message").hidden = !text;
  }

  // onSaved(true) after saving, so app.js knows where to go next
  async function open(client, spend, onSaved) {
    db = client; done = onSaved; old = spend || null;
    key = "spend-" + crypto.randomUUID();
    message("");
    $("spend-form").reset();
    $("spend-title").textContent = old ? "Change a spend" : "Log a spend";
    $("spend-button").textContent = old ? "Save change" : "Save";
    $("spend-date").value = old ? old.happened_on : today();
    $("spend-date").max = today();
    $("spend-pot").replaceChildren(new Option("Loading…", ""));
    $("spend-button").disabled = true;
    $("spend-after").textContent = "";
    if (old) {
      $("spend-amount").value = Number(old.amount).toFixed(2);
      $("spend-shop").value = old.shop_name || "";
      $("spend-note").value = old.note || "";
    }
    $("spend-amount").focus();
    try {
      const [drawers, shops] = await Promise.all([
        window.Pots.fetchDrawers(db),
        db.from("shops").select("name").order("name")
      ]);
      if (shops.error) throw shops.error;
      fillPots(drawers);
      $("shop-list").replaceChildren(...shops.data.map((s) => new Option(s.name)));
      $("spend-button").disabled = false;
      showAfter();
    } catch (error) {
      console.error(error);
      message("Couldn't load your pots. Check your internet and try again.");
    }
  }

  function fillPots(drawers) {
    options = new Map();
    const pick = new Option("Choose a pot", "");
    const groups = drawers.map((d) => {
      const group = document.createElement("optgroup");
      group.label = d.name;
      const pots = d.pots.map((p) => {
        // In a shared drawer, "Kids fund" is for spends that fit no single activity
        const general = d.shared && p.name.endsWith(" fund");
        const name = general ? d.name + ": general" : p.name;
        options.set(p.id, d.shared ? { name: d.name, balance: d.balance, group: d.name }
                                   : { name: p.name, balance: p.balance, group: p.id });
        return { name, general, option: new Option(name, p.id) };
      });
      pots.sort((a, b) => a.general - b.general || a.name.localeCompare(b.name));
      group.append(...pots.map((p) => p.option));
      return group;
    });
    $("spend-pot").replaceChildren(pick, ...groups);
    if (old && options.has(old.pot_id)) $("spend-pot").value = old.pot_id;
  }

  // "Water: €100.00 → €70.00", so an empty pot is no surprise
  function showAfter() {
    const pot = options.get($("spend-pot").value);
    const amount = Number($("spend-amount").value);
    const line = $("spend-after");
    if (!pot || !(amount > 0)) { line.textContent = ""; return; }
    const from = options.get(old && old.pot_id);
    const start = pot.balance + (from && from.group === pot.group ? Number(old.amount) : 0);
    const left = Math.round((start - amount) * 100) / 100;
    line.textContent = pot.name + ": " + eur(start) + " → " + eur(left) +
      (left < 0 ? ". That's more than it holds; you can still save it." : "");
    line.classList.toggle("over", left < 0);
  }

  $("spend-pot").addEventListener("change", showAfter);
  $("spend-amount").addEventListener("input", showAfter);

  $("spend-form").addEventListener("submit", async (event) => {
    event.preventDefault();
    const button = $("spend-button"), text = button.textContent;
    message("");
    button.disabled = true;
    button.textContent = "Saving…";
    try {
      const home = await db.from("households").select("id").limit(1).single();
      if (home.error) throw home.error;
      const { error } = await db.rpc("log_spend", {
        p_household_id: home.data.id, p_pot_id: $("spend-pot").value,
        p_amount: Math.round(Number($("spend-amount").value) * 100) / 100,
        p_date: $("spend-date").value, p_shop: $("spend-shop").value, p_note: $("spend-note").value,
        p_key: key, p_replaces: old ? old.id : null
      });
      if (error) throw error;
      done(true);
    } catch (error) {
      console.error(error);
      message(error.message === "ALREADY_CHANGED"
        ? "Someone already changed or removed this spend. Go back to History to see it."
        : "Couldn't confirm the save. Tap the button again: it can't be logged twice.");
    }
    button.disabled = false;
    button.textContent = text;
  });

  function clear() {
    old = null;
    options = new Map();
    $("spend-form").reset();
    $("spend-pot").replaceChildren();
    $("shop-list").replaceChildren();
    $("spend-after").textContent = "";
    message("");
  }

  window.Spend = { open, clear };
})();
