// Champagne Tower: the pots screen.
// Reads drawers, pots and live balances, then draws them. It never writes.
(function () {
  "use strict";
  const $ = (id) => document.getElementById(id);

  // The glasses at the top. Use a drawer name or a pot name.
  const FAVOURITES = ["Kids", "Emergency", "Medical", "Holidays"];

  let openDrawer = null; // which drawer is open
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
      db.from("drawers").select("id, name, shares_balance").order("sort_order"),
      db.from("pots")
        .select("id, name, drawer_id, pot_settings(monthly_need, cap_amount)")
        .eq("held_in", "savings")               // liquid and outside money isn't tracked here
        .is("retired_at", null)
        .is("pot_settings.valid_to", null),     // current settings only
      db.from("pot_balances").select("pot_id, balance")
    ]);
    const failed = answers.find((a) => a.error);
    if (failed) throw failed.error;

    const [drawers, pots, balances] = answers.map((a) => a.data);
    const balanceOf = new Map(balances.map((b) => [b.pot_id, Number(b.balance)]));
    const all = pots.map((p) => {
      const now = p.pot_settings[0] || {};
      return {
        name: p.name,
        drawer: p.drawer_id,
        balance: balanceOf.get(p.id) || 0,
        need: Number(now.monthly_need || 0),
        cap: now.cap_amount == null ? null : Number(now.cap_amount)
      };
    });

    const list = drawers.map((d) => ({
      name: d.name,
      shared: d.shares_balance,
      pots: all.filter((p) => p.drawer === d.id)
    }));
    const loose = all.filter((p) => !p.drawer); // a pot nobody has filed yet still counts
    if (loose.length) list.push({ name: "Not in a drawer", shared: false, pots: loose });

    for (const d of list) {
      d.balance = sum(d.pots, (p) => p.balance);
      d.need = sum(d.pots, (p) => p.need);
      const capped = d.pots.find((p) => p.cap != null);
      d.cap = d.shared && capped ? capped.cap : null;
      d.pots.sort((a, b) => b.balance - a.balance || b.need - a.need || a.name.localeCompare(b.name));
    }
    return list.filter((d) => d.pots.length && !(d.name === "Unassigned" && d.balance === 0));
  }

  // ---- 2. Draw ----------------------------------------------------------
  // A glass is full at its ceiling or, with no ceiling, at one month's need.
  function glass(item) {
    const size = item.cap || item.need;
    const level = size ? Math.max(0, Math.min(1, item.balance / size)) : (item.balance > 0 ? 1 : 0);
    const h = 34 * level;
    const picture = el("div");
    picture.innerHTML = // numbers only, so safe as HTML
      `<svg aria-hidden="true" width="84" height="66" viewBox="0 0 84 66" fill="none">
        <rect x="0" y="${38 - h}" width="84" height="${h}" fill="#E3BE62"/>
        <path d="M0 0H84V66H0ZM6 4C7 28 22 38 42 38C62 38 77 28 78 4Z" fill="#FFF" fill-rule="evenodd"/>
        <path d="M6 4H78C77 28 62 38 42 38C22 38 7 28 6 4ZM42 38V61M25 63H59" stroke="#1A1714" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>
      </svg>`;
    const goal = item.cap ? "of " + short(item.cap) : item.need ? short(item.need) + " a month" : "";
    return el("div", "glass", picture, el("span", "", item.name),
      el("b", "money", eur(item.balance)), el("span", "small", goal));
  }

  function potRow(p) {
    const name = el("span", "", p.name);
    if (p.cap) name.append(" ", el("span", "small", "of " + short(p.cap)));
    return el("div", "row", name, el("span", "money", eur(p.balance)));
  }

  // Inside a shared drawer, pots show what they cost or have spent, not a balance.
  function sharedRow(p) {
    const facts = [];
    if (p.need) facts.push(short(p.need) + " a month");
    if (p.balance < 0) facts.push(eur(-p.balance) + " spent");
    return el("div", "row", el("span", "", p.name), el("span", "money small", facts.join(" · ")));
  }

  function drawerBlock(d, redraw) {
    const open = openDrawer === d.name;
    const sign = el("span", "sign", open ? "−" : "+");
    sign.setAttribute("aria-hidden", "true");
    const button = el("button", "", sign, el("span", "name", d.name), el("span", "money", eur(d.balance)));
    button.type = "button";
    button.setAttribute("aria-expanded", String(open));
    button.addEventListener("click", () => {
      openDrawer = open ? null : d.name;
      redraw(d.name);
    });

    const block = el("div", "drawer", button);
    if (open) {
      const inside = el("div", "inside");
      if (d.shared) {
        inside.append(el("p", "small", "One shared balance" + (d.cap ? ", up to " + short(d.cap) : "")));
        inside.append(...d.pots.filter((p) => !p.name.endsWith(" fund")).map(sharedRow));
      } else {
        inside.append(...d.pots.map(potRow));
      }
      block.append(inside);
    }
    return block;
  }

  function draw(drawers) {
    $("total").textContent = eur(sum(drawers, (d) => d.balance));

    const everything = [...drawers, ...drawers.filter((d) => !d.shared).flatMap((d) => d.pots)];
    const favourites = FAVOURITES.map((n) => everything.find((x) => x.name === n)).filter(Boolean);
    $("favourites").replaceChildren(...favourites.map(glass));
    $("favourites-section").hidden = !favourites.length;

    const redraw = (focusOn) => {
      const blocks = drawers.map((d) => drawerBlock(d, redraw));
      $("drawers").replaceChildren(...blocks);
      const i = drawers.findIndex((d) => d.name === focusOn);
      if (i >= 0) blocks[i].querySelector("button").focus();
    };
    redraw();
    $("drawers-section").hidden = !drawers.length;
  }

  // ---- 3. What app.js uses ----------------------------------------------
  function clear() {
    latest += 1;
    openDrawer = null;
    $("total").textContent = "…";
    $("favourites").replaceChildren();
    $("drawers").replaceChildren();
    $("favourites-section").hidden = $("drawers-section").hidden = true;
    message("");
  }

  async function load(db) {
    const mine = (latest += 1);
    const month = new Date().toLocaleDateString("en-GB", { month: "long", year: "numeric" });
    document.querySelectorAll("[data-month]").forEach((e) => { e.textContent = month; });
    try {
      const drawers = await fetchDrawers(db);
      if (mine !== latest) return;
      message(drawers.length ? "" : "No pots yet for this login.");
      draw(drawers);
    } catch (error) {
      if (mine !== latest) return;
      console.error(error);
      message("Couldn't load the latest balances. Check your internet and refresh.");
    }
  }

  window.Pots = { load, clear };
})();
