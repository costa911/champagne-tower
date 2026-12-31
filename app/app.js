// Champagne Tower: login, logout, and which screen to show.
// The pots screen is drawn by pots.js, the payday pour by pour.js,
// Log a spend by spend.js, History by history.js, Your pots by manage.js,
// Interest by interest.js and bank transfers by transfers.js.
(function () {
  "use strict";
  const $ = (id) => document.getElementById(id);

  function showMessage(text) {
    $("message").textContent = text || "";
    $("message").hidden = !text;
  }

  // ---- Start-up checks -------------------------------------------------
  const { url, key } = window.CONFIG || {};
  function show(id) {
    for (const s of ["login-screen", "pots", "pour", "spend", "history", "manage", "interest", "transfers", "menu"]) $(s).hidden = s !== id;
    window.scrollTo(0, 0);
  }

  if (!window.supabase) {
    show("login-screen");
    showMessage("Couldn't load the app. Check your internet and refresh.");
    return;
  }
  if (!key || !key.startsWith("sb_publishable_")) {
    show("login-screen");
    showMessage("Setup: config.js needs the publishable key (starts with sb_publishable_).");
    return;
  }
  const db = window.supabase.createClient(url, key);

  // ---- Turn technical errors into plain English ------------------------
  function explain(error) {
    if (error.code === "invalid_credentials") return "Email or password is wrong. Try again.";
    if (error.status === 429) return "Too many tries. Wait a minute, then try again.";
    if (error.name === "AuthRetryableFetchError") return "Can't reach the server. Check your internet and try again.";
    return "Something went wrong: " + error.message;
  }

  // ---- Screens ---------------------------------------------------------
  function showPots() {
    show("pots");
    return window.Pots.load(db);
  }

  function showPour(again) { // again = a removed pour, to fill the form with
    show("pour");
    window.Pour.open(db, again);
  }
  function showHistory() {
    show("history");
    return window.SpendHistory.load(db, { changeSpend: showSpend, pourAgain: showPour });
  }
  let backTo = showPots; // where Log a spend returns to
  function showSpend(entry, kind) { // entry = one to change; kind = "spend" or "income"
    backTo = $("history").hidden ? showPots : showHistory;
    show("spend");
    window.Spend.open(db, entry, kind || "spend", () => backTo());
  }

  // ---- Buttons ---------------------------------------------------------
  $("login").addEventListener("submit", async (event) => {
    event.preventDefault();
    showMessage("");
    $("login-button").disabled = true;
    $("login-button").textContent = "Logging in…";

    const { data, error } = await db.auth.signInWithPassword({
      email: $("email").value.trim(),
      password: $("password").value
    });

    $("password").value = "";
    if (error) {
      showMessage(explain(error));
    } else {
      showPots();
    }
    $("login-button").disabled = false;
    $("login-button").textContent = "Log in";
  });

  $("logout").addEventListener("click", async () => {
    await db.auth.signOut({ scope: "local" }); // this device only
    window.Pour.clear();
    window.Spend.clear();
    window.SpendHistory.clear();
    window.Manage.clear();
    window.Interest.clear();
    window.Transfers.clear();
    window.Pots.clear(); // leave no figures behind on a shared device
    showMessage("");
    show("login-screen");
  });

  $("open-pour").addEventListener("click", () => showPour());
  $("close-pour").addEventListener("click", showPots);
  $("one-pot").addEventListener("click", () => showSpend(null, "income"));
  $("open-manage").addEventListener("click", () => { show("manage"); window.Manage.open(db); });
  $("close-manage").addEventListener("click", showPots);
  $("open-interest").addEventListener("click", () => { show("interest"); window.Interest.open(db, showPots); });
  $("close-interest").addEventListener("click", showPots);
  const showTransfers = () => { show("transfers"); window.Transfers.open(db); };
  for (const id of ["open-transfers", "go-transfers", "done-transfers"]) $(id).addEventListener("click", showTransfers);
  $("close-transfers").addEventListener("click", showPots);
  $("close-spend").addEventListener("click", () => backTo());
  const go = { pots: showPots, spend: () => showSpend(), history: showHistory };
  document.querySelectorAll("[data-go]").forEach((b) => b.addEventListener("click", () => go[b.dataset.go]()));
  $("done-button").addEventListener("click", showPots);

  $("open-menu").addEventListener("click", () => { show("menu"); $("close-menu").focus(); });
  $("close-menu").addEventListener("click", () => { show("pots"); $("open-menu").focus(); });
  $("menu-pots").addEventListener("click", showPots);

  // Coming back to the app? Fetch fresh balances: someone else may have spent.
  document.addEventListener("visibilitychange", () => {
    if (!document.hidden && !$("pots").hidden) window.Pots.load(db);
  });

  // ---- On opening: still logged in from last time? ---------------------
  db.auth.getSession().then(({ data }) => {
    if (data.session) showPots();
    else show("login-screen");
  });
})();
