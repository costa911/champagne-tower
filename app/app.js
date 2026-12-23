// Champagne Tower: login, logout, and which screen to show.
(function () {
  "use strict";
  const $ = (id) => document.getElementById(id);

  function showMessage(text) {
    $("message").textContent = text || "";
    $("message").hidden = !text;
  }

  // ---- Start-up checks -------------------------------------------------
  const { url, key } = window.CONFIG || {};
  if (!window.supabase) {
    showMessage("Couldn't load the app. Check your internet and refresh.");
    return;
  }
  if (!key || !key.startsWith("sb_publishable_")) {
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
  function showLogin() {
    $("home").hidden = true;
    $("login").hidden = false;
  }

  async function showHome(user) {
    // RLS filters these: you only ever get your own household's rows.
    const [member, pots] = await Promise.all([
      db.from("household_members")
        .select("display_name, households(name)")
        .eq("user_id", user.id)
        .maybeSingle(),
      db.from("pots").select("id", { count: "exact", head: true })
    ]);

    $("login").hidden = true;
    $("home").hidden = false;

    if (member.error || pots.error) {
      $("welcome").textContent = "Logged in";
      $("summary").textContent = "";
      showMessage("Logged in, but couldn't load your household. Refresh to try again.");
      return;
    }
    if (!member.data) {
      $("welcome").textContent = "Logged in";
      $("summary").textContent = "This login isn't in a household yet.";
      return;
    }
    $("welcome").textContent = "Welcome, " + member.data.display_name;
    $("summary").textContent =
      member.data.households.name + " · " + pots.count + (pots.count === 1 ? " pot" : " pots");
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
      await showHome(data.user);
    }
    $("login-button").disabled = false;
    $("login-button").textContent = "Log in";
  });

  $("logout").addEventListener("click", async () => {
    await db.auth.signOut({ scope: "local" }); // this device only
    showMessage("");
    showLogin();
  });

  // ---- On opening: still logged in from last time? ---------------------
  db.auth.getSession().then(({ data }) => {
    if (data.session) showHome(data.session.user);
    else showLogin();
  });
})();
