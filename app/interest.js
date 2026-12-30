// Champagne Tower: automatic daily interest.
// add() runs each time the pots load and fills in any missing days.
(function () {
  "use strict";
  const $ = (id) => document.getElementById(id);
  const eur = (n) => "€" + Number(n).toLocaleString("en-GB", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  const pad = (n) => String(n).padStart(2, "0");
  const iso = (d) => d.getFullYear() + "-" + pad(d.getMonth() + 1) + "-" + pad(d.getDate());
  const plusOne = (text) => {
    const [y, m, d] = text.split("-").map(Number);
    return iso(new Date(y, m - 1, d + 1));
  };
  const day = (text) => {
    const [y, m, d] = text.split("-").map(Number);
    return new Date(y, m - 1, d).toLocaleDateString("en-GB", { day: "numeric", month: "long", year: "numeric" });
  };

  let db = null, home = null, total = 0, done = null;

  // A failure here must never stop the pots from showing; it catches up next time.
  async function add(client) {
    const { error } = await client.rpc("add_interest", { p_today: iso(new Date()) });
    if (error) console.error(error);
  }

  function message(text) {
    $("interest-message").textContent = text || "";
    $("interest-message").hidden = !text;
  }

  function showEstimate() {
    const rate = Number($("interest-rate").value);
    $("interest-estimate").textContent = rate > 0 && total > 0
      ? "About " + eur(total * rate / 100 / 365) + " a day on " + eur(total) + "."
      : "0 turns interest off.";
  }

  async function open(client, onSaved) {
    db = client; done = onSaved;
    message("");
    $("interest-form").reset();
    $("interest-now").textContent = $("interest-estimate").textContent = "";
    $("interest-save").disabled = true;
    try {
      const [house, drawers, rates, last] = await Promise.all([
        db.from("households").select("id").limit(1).single(),
        window.Pots.fetchDrawers(db),
        db.from("interest_rates").select("valid_from, annual_rate, pot_id").order("valid_from", { ascending: false }),
        db.from("entries").select("effective_date").eq("entry_type", "interest")
          .order("effective_date", { ascending: false }).limit(1)
      ]);
      const failed = [house, rates, last].find((a) => a.error);
      if (failed) throw failed.error;
      home = house.data.id;
      const pots = drawers.flatMap((d) => d.pots);
      total = Math.round(pots.reduce((t, p) => t + p.balance, 0) * 100) / 100;
      $("interest-pot").replaceChildren(new Option("Choose a pot", ""), ...pots
        .slice().sort((a, b) => a.name.localeCompare(b.name)).map((p) => new Option(p.name, p.id)));

      const newest = rates.data[0];
      if (newest) {
        $("interest-rate").value = Number(newest.annual_rate);
        $("interest-pot").value = pots.some((p) => p.id === newest.pot_id) ? newest.pot_id : "";
        $("interest-now").textContent = Number(newest.annual_rate) + "% from " + day(newest.valid_from) + ".";
      } else {
        const usual = pots.find((p) => p.name === "Revolut savings");
        if (usual) $("interest-pot").value = usual.id;
        $("interest-now").textContent = "Not set up yet.";
      }
      // Days already added keep their rate, so a change starts after them
      const tomorrow = plusOne(iso(new Date()));
      const added = last.data.length ? plusOne(last.data[0].effective_date) : "";
      $("interest-from").min = added;
      $("interest-from").value = added > tomorrow ? added : tomorrow;
      showEstimate();
      $("interest-save").disabled = false;
    } catch (error) {
      console.error(error);
      message("Couldn't load your interest settings. Check your internet and try again.");
    }
  }

  $("interest-rate").addEventListener("input", showEstimate);
  $("interest-form").addEventListener("submit", async (event) => {
    event.preventDefault();
    const button = $("interest-save");
    message("");
    button.disabled = true;
    button.textContent = "Saving…";
    const { error } = await db.rpc("set_interest", {
      p_household_id: home, p_rate: Number($("interest-rate").value),
      p_pot_id: $("interest-pot").value, p_from: $("interest-from").value
    });
    button.disabled = false;
    button.textContent = "Save";
    if (!error) { done(); return; }
    console.error(error);
    message(error.message === "ALREADY_ADDED"
      ? "Interest has already been added for that day. Choose a later start date."
      : "Couldn't save. Check your internet and try again.");
  });

  function clear() {
    home = null; total = 0;
    $("interest-form").reset();
    $("interest-pot").replaceChildren();
    $("interest-now").textContent = $("interest-estimate").textContent = "";
    message("");
  }

  window.Interest = { add, open, clear };
})();
