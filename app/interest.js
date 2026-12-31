// Champagne Tower: automatic daily interest, with a daily report and trend line.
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

  // ---- The daily report ---------------------------------------------------
  let days = [];   // oldest first: { day, interest, rate, balance }
  let range = 30;  // days on the chart; 0 = all
  let more = false;
  let editing = null; // the day being corrected

  function el(tag, className, ...children) {
    const e = document.createElement(tag);
    if (className) e.className = className;
    e.append(...children);
    return e;
  }
  const total2 = (list) => Math.round(list.reduce((t, x) => t + Math.round(x.interest * 100), 0)) / 100;
  const time = (text) => { const [y, m, d] = text.split("-").map(Number); return Date.UTC(y, m - 1, d) / 864e5; };
  const brief = (text) => day(text).replace(/ \d{4}$/, "").replace(/([A-Z][a-z]{2})[a-z]+/, "$1");

  async function loadReport() {
    const all = [];
    for (let from = 0; ; from += 1000) { // the API returns 1,000 rows at most
      const { data, error } = await db.from("interest_by_day").select("day, interest, annual_rate, balance, worked_out")
        .order("day", { ascending: false }).range(from, from + 999);
      if (error) throw error;
      all.push(...data);
      if (data.length < 1000) break;
    }
    days = all.reverse().map((r) => ({ day: r.day, interest: Number(r.interest), worked: Number(r.worked_out),
      rate: r.annual_rate == null ? null : Number(r.annual_rate), balance: r.balance == null ? null : Number(r.balance) }));
    drawReport();
  }

  function drawReport() {
    $("report").hidden = !days.length;
    $("report-empty").hidden = days.length > 0;
    if (!days.length) return;
    const last = days[days.length - 1], thisMonth = iso(new Date()).slice(0, 7), thisYear = thisMonth.slice(0, 4);
    const tile = (label, value) => el("div", "tile", el("span", "small", label), el("b", "money", value));
    $("report-tiles").replaceChildren(
      tile(brief(last.day), eur(last.interest)),
      tile("This month", eur(total2(days.filter((d) => d.day.startsWith(thisMonth))))),
      tile("This year", eur(total2(days.filter((d) => d.day.startsWith(thisYear))))));

    const cut = range ? time(last.day) - range : -Infinity;
    const shown = days.filter((d) => time(d.day) > cut);
    document.querySelectorAll("#report-range button").forEach((b) => b.setAttribute("aria-pressed", String(Number(b.dataset.days) === range)));
    drawChart(shown);

    const newest = shown.slice().reverse(), rows = more ? newest : newest.slice(0, 14);
    $("report-rows").replaceChildren(...rows.flatMap((d) => {
      const change = el("button", "link", "Edit");
      change.type = "button";
      change.setAttribute("aria-label", "Edit interest for " + day(d.day));
      change.setAttribute("aria-expanded", String(editing === d.day));
      change.addEventListener("click", () => {
        editing = editing === d.day ? null : d.day;
        drawReport();
        if (editing) $("day-amount").select();
      });
      const row = el("tr", "", el("td", "", brief(d.day)),
        el("td", "money", d.balance == null ? "–" : eur(d.balance)), el("td", "money", d.rate == null ? "–" : d.rate + "%"),
        el("td", "money", eur(d.interest), ...(d.interest === d.worked ? [] : [el("span", "small edited", "edited")])),
        el("td", "", change));
      return editing === d.day ? [row, editRow(d)] : [row];
    }));
    $("report-more").hidden = newest.length <= 14;
    $("report-more").textContent = more ? "Show fewer days" : "Show all " + newest.length + " days";
  }

  // Type what the bank really paid. The app's own figure is kept in the log.
  function editRow(d) {
    const input = el("input");
    input.id = "day-amount";
    input.type = "number"; input.inputMode = "decimal"; input.min = "0"; input.step = "0.01"; input.required = true;
    input.value = d.interest.toFixed(2);
    const label = el("label", "", "What Revolut paid on " + brief(d.day));
    label.htmlFor = input.id;
    const hint = el("span", "hint");
    const showRate = () => {
      hint.textContent = "The app worked out " + eur(d.worked) + "." + (d.balance > 0 && input.value !== ""
        ? " This amount means a rate of " + (Number(input.value) * 36500 / d.balance).toFixed(3) + "%." : "");
    };
    input.addEventListener("input", showRate);
    showRate();

    const saveIt = el("button", "", "Save");
    const cancel = el("button", "quiet", "Cancel");
    cancel.type = "button";
    cancel.addEventListener("click", () => { editing = null; drawReport(); });
    const form = el("form", "", el("div", "field", label, input, hint), el("div", "buttons", saveIt, cancel));
    const send = async (amount) => {
      message("");
      form.querySelectorAll("button").forEach((b) => { b.disabled = true; });
      try {
        const { error } = await db.rpc("set_day_interest", { p_household_id: home, p_day: d.day, p_amount: amount });
        if (error) throw error;
        editing = null;
        await loadReport();
        total = (await window.Transfers.status(db)).inAccount;
        showEstimate();
      } catch (error) {
        console.error(error);
        form.querySelectorAll("button").forEach((b) => { b.disabled = false; });
        message(error.message === "POT_CLOSED"
          ? "That day's interest went into a pot that's now closed. Open the pot again to change it."
          : "Couldn't confirm the change. Try again: it can't be counted twice.");
        window.scrollTo(0, 0);
      }
    };
    form.addEventListener("submit", (event) => { event.preventDefault(); send(Math.round(Number(input.value) * 100) / 100); });
    if (d.interest !== d.worked) {
      const back = el("button", "link", "Go back to the app's " + eur(d.worked));
      back.type = "button";
      back.addEventListener("click", () => send(d.worked));
      form.append(back);
    }
    const cell = el("td", "edit-day", form);
    cell.colSpan = 5;
    return el("tr", "", cell);
  }

  // One line: interest per day. Numbers and dates only, so safe as HTML.
  function drawChart(list) {
    const W = 350, H = 190, L = 46, R = 12, T = 14, B = 28;
    const values = list.map((d) => d.interest);
    const low = Math.min(...values), high = Math.max(...values);
    // gridlines at round steps with at least 1 cent between them
    const step = [0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1, 2, 5, 10, 20, 50].find((s) => (high - low) / s <= 3) || 100;
    let from = Math.floor(low / step + 1e-9) * step, to = Math.ceil(high / step - 1e-9) * step;
    if (to - from < step * 1.5) { from = Math.max(0, from - step); to += step; }
    const t0 = time(list[0].day), t1 = time(list[list.length - 1].day);
    const x = (d) => t1 === t0 ? (L + W - R) / 2 : L + (W - L - R) * (time(d.day) - t0) / (t1 - t0);
    const y = (v) => T + (H - T - B) * (to - v) / (to - from);
    let grid = "";
    for (let i = 0; from + i * step <= to + 1e-9; i++) {
      const v = from + i * step;
      grid += `<line x1="${L}" x2="${W - R}" y1="${y(v)}" y2="${y(v)}" stroke="#E8DFC8"/><text x="${L - 7}" y="${y(v) + 4}" text-anchor="end">${eur(v)}</text>`;
    }
    const ends = t1 === t0 ? `<text x="${x(list[0])}" y="${H - 7}" text-anchor="middle">${brief(list[0].day)}</text>`
      : `<text x="${L}" y="${H - 7}">${brief(list[0].day)}</text><text x="${W - R}" y="${H - 7}" text-anchor="end">${brief(list[list.length - 1].day)}</text>`;
    const end = list[list.length - 1];
    $("report-chart").innerHTML = `<svg viewBox="0 0 ${W} ${H}" role="img" aria-label="Interest per day. The table below has every value.">
      <g font-size="12" fill="#5F574B">${grid}${ends}</g>
      <polyline fill="none" stroke="#7A5C14" stroke-width="2" stroke-linejoin="round" stroke-linecap="round" points="${list.map((d) => x(d) + "," + y(d.interest)).join(" ")}"/>
      <line id="chart-cross" y1="${T}" y2="${H - B}" stroke="#5F574B" stroke-dasharray="3 3" visibility="hidden"/>
      <circle id="chart-dot" cx="${x(end)}" cy="${y(end.interest)}" r="4.5" fill="#7A5C14" stroke="#fff" stroke-width="2"/></svg>`;
    const say = (d) => { $("report-read").textContent = day(d.day) + ": " + eur(d.interest) + (d.balance == null ? "" : " on " + eur(d.balance)); };
    const rest = () => {
      if (list.length === 1) $("report-read").textContent = "One day so far. The line starts once there are two.";
      else say(end);
    };
    rest();
    const svg = $("report-chart").firstElementChild;
    const point = (d, on) => {
      $("chart-dot").setAttribute("cx", x(d)); $("chart-dot").setAttribute("cy", y(d.interest));
      $("chart-cross").setAttribute("x1", x(d)); $("chart-cross").setAttribute("x2", x(d));
      $("chart-cross").setAttribute("visibility", on ? "visible" : "hidden");
    };
    const touch = (event) => { // nearest day to the finger or mouse
      const box = svg.getBoundingClientRect(), at = (event.clientX - box.left) * W / box.width;
      const near = list.reduce((a, b) => (Math.abs(x(b) - at) < Math.abs(x(a) - at) ? b : a));
      point(near, true); say(near);
    };
    svg.addEventListener("pointermove", touch);
    svg.addEventListener("pointerdown", touch);
    svg.addEventListener("pointerleave", (event) => { if (event.pointerType === "mouse") { point(end, false); rest(); } });
  }

  document.querySelectorAll("#report-range button").forEach((b) => b.addEventListener("click", () => {
    range = Number(b.dataset.days); more = false; editing = null; drawReport();
  }));
  $("report-more").addEventListener("click", () => { more = !more; drawReport(); });

  async function open(client, onSaved) {
    db = client; done = onSaved;
    message("");
    $("interest-form").reset();
    $("interest-now").textContent = $("interest-estimate").textContent = "";
    $("interest-save").disabled = true;
    range = 30; more = false; editing = null; days = [];
    $("report").hidden = $("report-empty").hidden = true;
    try {
      await add(db);
      await loadReport();
      const [house, drawers, rates, last, bank] = await Promise.all([
        db.from("households").select("id").limit(1).single(),
        window.Pots.fetchDrawers(db),
        db.from("interest_rates").select("valid_from, annual_rate, pot_id").order("valid_from", { ascending: false }),
        db.from("entries").select("effective_date").eq("entry_type", "interest")
          .order("effective_date", { ascending: false }).limit(1),
        window.Transfers.status(db)
      ]);
      const failed = [house, rates, last].find((a) => a.error);
      if (failed) throw failed.error;
      home = house.data.id;
      const pots = drawers.flatMap((d) => d.pots);
      total = bank.inAccount; // money still on its way earns nothing yet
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
      message("Couldn't load your interest. Check your internet and try again.");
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
    home = null; total = 0; days = []; editing = null;
    for (const id of ["report-tiles", "report-chart", "report-rows"]) $(id).replaceChildren();
    $("report-read").textContent = "";
    $("report").hidden = true;
    $("interest-form").reset();
    $("interest-pot").replaceChildren();
    $("interest-now").textContent = $("interest-estimate").textContent = "";
    message("");
  }

  window.Interest = { add, open, clear };
})();
