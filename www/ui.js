const containerName = "mihomo-proxy-ros";
const defaultEnvListName = "MihomoProxyRoS";

function mtEscape(value) {
  // `$` в двойных кавычках RouterOS раскрывает как подстановку переменной
  // ($1 в md5-хеше пароля превратился бы в пустоту) — экранируем как \$.
  let s = String(value).replace(/\\/g, "\\\\").replace(/"/g, '\\"').replace(/\$/g, "\\$");
  // Winbox/SSH-терминал MikroTik режет не-ASCII (особенно supplementary-plane:
  // флаги 🇷🇺 = два U+1F1xx). RouterOS строки поддерживают hex-escape \HH
  // (без `x`, в отличие от C/Python — `\xHH` парсер отвергает как "expected
  // value"). Каждый не-ASCII символ кодируем как набор \HH по байтам UTF-8;
  // после RouterOS-парсинга в env уходят исходные байты, mihomo regex
  // матчит их 1:1. Флаг /u нужен чтобы regex обходил code points, а не
  // 16-битные code units (иначе суррогатные пары ломаются на TextEncoder).
  return s.replace(/[^\x00-\x7F]/gu, (ch) => {
    let out = "";
    for (const b of new TextEncoder().encode(ch)) {
      out += "\\" + b.toString(16).toUpperCase().padStart(2, "0");
    }
    return out;
  });
}

function envKey(name) { return "mihomo-env:" + name; }
function originalKey(name) { return "mihomo-original:" + name; }
function originalPresentKey(name) { return "mihomo-original-present:" + name; }
function pageKey(name) { return "mihomo-page:" + name; }

// --- Хранилище состояния панели ---
// Значения env — это секреты: LINK/SUB_LINK с UUID и паролями, SUB_LINK_HEADERS
// с токенами, UI_SECRET, пароли SOCKS/MIXED_IN_USER, а в mihomo-tool:* оседают
// сконвертированные подписки. localStorage лежит в профиле браузера открытым
// текстом и переживает закрытие вкладки, поэтому такие ключи туда больше не
// пишутся: они живут в памяти вкладки, а персистентность даёт серверный
// черновик /cgi-bin/draft (tmpfs контейнера, закрыт basic auth).
// На диск браузера кладём только не-секретный UI-стейт.
const DISK_KEYS_RE = /^mihomo-(theme$|tab:|command-env-list$|bc-form:|bc1-form:|bdc-form:|bc-domains$|bc1-domains$|bdc-domains$|bc-job$|bc1-job$|bdc-job$)/;
let draftSyncTimer = null;
let draftLoadInFlight = false;
const Store = {
  mem: new Map(),
  migrated: false,

  // Разовый перенос: старые версии писали секреты на диск. Поднимаем их в
  // память, чтобы ничего не потерять, и вычищаем с диска.
  init() {
    let ls;
    try { ls = window.localStorage; } catch (e) { return; }
    const evict = [];
    for (let i = 0; i < ls.length; i++) {
      const k = ls.key(i);
      if (!k || !k.startsWith("mihomo-") || DISK_KEYS_RE.test(k)) continue;
      this.mem.set(k, ls.getItem(k));
      evict.push(k);
    }
    evict.forEach((k) => { try { ls.removeItem(k); } catch (e) {} });
    this.migrated = evict.length > 0;
  },

  get(k) {
    if (this.mem.has(k)) return this.mem.get(k);
    try { return window.localStorage.getItem(k); } catch (e) { return null; }
  },

  set(k, v) {
    const value = String(v);
    if (DISK_KEYS_RE.test(k)) {
      try { window.localStorage.setItem(k, value); } catch (e) { this.mem.set(k, value); }
    } else {
      this.mem.set(k, value);
    }
    // Раньше синк вызывался вручную в отдельных местах, и часть setItem'ов
    // оставалась только в localStorage. Теперь хранилище невечное (память),
    // поэтому любой записанный ключ обязан уехать на сервер сам.
    if (!draftLoadInFlight && isPersistedDraftKey(k)) draftSaveDebounced();
  },

  remove(k) {
    this.mem.delete(k);
    try { window.localStorage.removeItem(k); } catch (e) {}
    if (!draftLoadInFlight && isPersistedDraftKey(k)) draftSaveDebounced();
  },

  keys() {
    const out = [];
    const seen = new Set();
    this.mem.forEach((_, k) => { seen.add(k); out.push(k); });
    try {
      const ls = window.localStorage;
      for (let i = 0; i < ls.length; i++) {
        const k = ls.key(i);
        if (k && !seen.has(k)) { seen.add(k); out.push(k); }
      }
    } catch (e) {}
    return out;
  }
};
Store.init();

// --- Серверная персистентность черновика ---
// Зеркалит состояние панели в /dev/shm/mihomo-ui/draft.json на сервере.
// Это единственное место, где черновик переживает перезагрузку страницы,
// закрытие браузера и чистый профиль. Сбрасывается рестартом контейнера.
// Регекс матчит ключи которые надо собирать в server-side draft и которые
// сигнализируют «локальные данные свежие» в draftLoadFromServer. Кроме того
// в whitelist'е ниже есть несколько фиксированных ключей без двоеточия
// (bc-domains, bc1-domains, bc-job, bc1-job) — они проверяются отдельно.
// `invalid` тоже включён: маркеры невалидных значений нужно гонять на сервер,
// иначе после browser-clear localStorage бейджи валидации остаются пустыми
// пока пользователь не зайдёт на проблемную страницу и не запустит валидатор.
const DRAFT_KEYS_RE = /^mihomo-(env|original|original-present|page|tab|theme|command-env-list|invalid|bc-form|bc1-form|bdc-form|tool):/;
function draftCollect() {
  const out = {};
  for (const k of Store.keys()) {
    if (!k) continue;
    if (k === "mihomo-theme" || k === "mihomo-command-env-list" ||
        k === "mihomo-bc-domains"  || k === "mihomo-bc-job" ||
        k === "mihomo-bc1-domains" || k === "mihomo-bc1-job" ||
        k === "mihomo-bdc-domains" || k === "mihomo-bdc-job" ||
        isPersistedDraftKey(k)) {
      out[k] = Store.get(k);
    }
  }
  return out;
}
function draftSaveDebounced() {
  if (draftSyncTimer) clearTimeout(draftSyncTimer);
  draftSyncTimer = setTimeout(() => {
    draftSyncTimer = null;
    const data = draftCollect();
    const body = JSON.stringify(data);
    fetch("/cgi-bin/draft", { method: "POST", headers: {"Content-Type":"application/json"}, body })
      .then(r => { if (!r.ok) console.warn("draft save HTTP", r.status); })
      .catch((e) => console.warn("draft save failed:", e));
  }, 500);
}
function isPersistedDraftKey(k) {
  if (!k) return false;
  if (DRAFT_KEYS_RE.test(k)) return true;
  // Сгенерированные команды RouterOS содержат значения env в открытом виде,
  // поэтому на диск браузера они не идут — но переживать переход между
  // страницами должны, значит едут в серверный черновик.
  if (k.startsWith("mihomo-last-commands-")) return true;
  // Фиксированные ключи (без двоеточия) — должны учитываться так же.
  if (k === "mihomo-bc-domains"  || k === "mihomo-bc-job")  return true;
  if (k === "mihomo-bc1-domains" || k === "mihomo-bc1-job") return true;
  if (k === "mihomo-bdc-domains" || k === "mihomo-bdc-job") return true;
  return false;
}

function draftLoadFromServer() {
  // Черновик тянем с сервера ВСЕГДА: секретные ключи живут в памяти вкладки и
  // умирают на каждом переходе между страницами, так что сервер — единственный
  // носитель состояния. Раньше загрузка пропускалась при непустом localStorage.
  // Исключение — разовая миграция со старой версии: поднятые с диска данные
  // свежее серверных, их наоборот отправляем наверх.
  if (Store.migrated) {
    Store.migrated = false;
    draftSaveDebounced();
    return Promise.resolve(false);
  }
  draftLoadInFlight = true;
  return fetch("/cgi-bin/draft")
    .then(r => r.json())
    .then(data => {
      if (!data || typeof data !== "object") return false;
      let n = 0;
      for (const k in data) {
        if (typeof data[k] === "string") {
          Store.set(k, data[k]);
          n++;
        }
      }
      return n > 0;
    })
    .catch(() => false)
    .finally(() => { draftLoadInFlight = false; });
}
// Дебаунс в 500 мс успевает не всегда: пользователь может уйти на другую
// страницу панели или закрыть вкладку сразу после ввода, а память вкладки
// умирает вместе с документом. Поэтому досылаем черновик принудительно.
function draftFlushNow() {
  if (!draftSyncTimer) return Promise.resolve();
  clearTimeout(draftSyncTimer);
  draftSyncTimer = null;
  const body = JSON.stringify(draftCollect());
  return fetch("/cgi-bin/draft", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body,
    keepalive: true
  }).catch(() => {});
}

// Переход по внутренней ссылке ждёт отправки черновика: иначе новая страница
// успела бы прочитать /cgi-bin/draft раньше, чем долетел POST со старой.
// Закрытие вкладки и уход в фон закрывает draftFlushSync (beforeunload /
// visibilitychange), он объявлен ниже.
function initDraftNavigationGuard() {
  document.addEventListener("click", (e) => {
    if (!draftSyncTimer || e.defaultPrevented || e.button !== 0) return;
    if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
    const a = e.target.closest ? e.target.closest("a[href]") : null;
    if (!a || a.target === "_blank" || a.hasAttribute("download")) return;
    let url;
    try { url = new URL(a.getAttribute("href"), location.href); } catch (err) { return; }
    if (url.origin !== location.origin) return;
    if (url.pathname === location.pathname && url.search === location.search) return;
    e.preventDefault();
    draftFlushNow().then(() => { location.href = url.href; });
  }, true);
}

function draftDeleteOnServer() {
  // resetUiDraft / resetCurrentPageDraft не должны оставлять серверный
  // снапшот — иначе после reload черновик «возродится» с сервера.
  fetch("/cgi-bin/draft", { method: "POST", headers: {"Content-Type":"application/json"}, body: "{}" })
    .catch(() => {});
}

function getEnvListName() {
  const el = document.getElementById("commandEnvList");
  const value = el ? el.value.trim() : "";
  return value || defaultEnvListName;
}

function fieldValue(el) {
  if (el.type === "checkbox") return el.checked ? "true" : "false";
  return el.value.trim();
}

function setFieldValue(el, value) {
  if (el.type === "checkbox") el.checked = value === "true";
  else el.value = value;
}

function checkerDomainsValue(id) {
  const el = document.getElementById(id);
  return (el ? el.value : "")
    .split(/\r?\n/)
    .map((line) => line.replace(/\s+#.*$/, "").trim())
    .filter(Boolean)
    .join("\n");
}

// --- Скрытые значения секретов ---
// Секретные env (LINK*, SUB_LINK*, *_HEADERS, SOCKS*, MIXED_IN_USER*,
// UI_SECRET) сервер в HTML не печатает: в поле пусто + data-secret-hidden.
// Пока поле не раскрыто, старое значение нам неизвестно — вместо него
// в original кладётся этот маркер. Он никогда не равен введённому значению,
// поэтому команда `envs/set` формируется корректно и без знания старого.
const SECRET_UNKNOWN = "\u0000secret-unknown";

function isSecretHidden(el) {
  return !!(el && el.dataset && el.dataset.secretHidden === "1");
}

function rememberField(el) {
  if (!el.name) return;
  if (isSecretHidden(el)) {
    // Поле ещё замаскировано. Пустое — пользователь ничего не вводил,
    // значит и менять нечего: не затираем серверное значение.
    if (fieldValue(el) === "") return;
    // Первый ввод в скрытое поле: старое значение так и осталось неизвестным.
    Store.set(originalKey(el.name), SECRET_UNKNOWN);
    Store.set(originalPresentKey(el.name), "1");
    secretMarkRevealed(el);
  }
  if (Store.get(originalKey(el.name)) === null) {
    Store.set(originalKey(el.name), fieldValue(el));
    Store.set(originalPresentKey(el.name), "0");
  }
  Store.set(envKey(el.name), fieldValue(el));
  Store.set(pageKey(el.name), location.pathname);
  draftSaveDebounced();
}

function secretInputByName(name) {
  return document.querySelector(`[name="${cssEscape(name)}"][data-secret]`);
}

function cssEscape(value) {
  if (window.CSS && CSS.escape) return CSS.escape(value);
  return String(value).replace(/["\\]/g, "\\$&");
}

function displayFileName(name) {
  const value = String(name || "");
  if (!/\\x[0-9a-f]{2}/i.test(value) || typeof TextDecoder === "undefined") return value;
  return value.replace(/(?:\\x[0-9a-f]{2})+/gi, (escaped) => {
    const bytes = escaped.match(/[0-9a-f]{2}/gi).map((hex) => parseInt(hex, 16));
    try { return new TextDecoder("utf-8", { fatal: true }).decode(new Uint8Array(bytes)); }
    catch (e) { return escaped; }
  });
}

// Снимает маску с поля: убирает placeholder-«задано» и кнопку «Показать».
function secretMarkRevealed(el) {
  if (!el) return;
  delete el.dataset.secretHidden;
  el.removeAttribute("placeholder");
  const btn = document.querySelector(`.secret-reveal[data-secret-for="${cssEscape(el.name)}"]`);
  if (btn) btn.remove();
}

// Запрос значений с сервера. Возвращает {NAME: value}. Секреты отдаются
// только по явному reveal=1 — обычный env-state их не печатает, чтобы они
// не оседали в ответах, которые можно закэшировать.
async function fetchSecretValues(names) {
  if (!names || !names.length) return {};
  const res = await fetch("/cgi-bin/env-state?reveal=1", {
    method: "POST",
    headers: { "Content-Type": "text/plain; charset=UTF-8" },
    body: names.join("\n")
  });
  if (!res.ok) throw new Error("HTTP " + res.status);
  const data = await res.json();
  const env = (data && data.env) || {};
  const out = {};
  names.forEach((n) => {
    const item = env[n];
    if (item && item.present) out[n] = String(item.value || "");
  });
  return out;
}

// Раскрыть одно поле по кнопке «Показать» или по клику внутрь составной строки.
async function revealSecret(node) {
  const input = node && node.dataset && node.dataset.secretFor
    ? secretInputByName(node.dataset.secretFor)
    : node;
  if (!isSecretHidden(input) || input.dataset.secretBusy === "1") return;
  input.dataset.secretBusy = "1";
  try {
    const values = await fetchSecretValues([input.name]);
    const value = values[input.name];
    if (value === undefined) throw new Error("значение не найдено");
    input.value = value;
    // password-поле после раскрытия всё равно показывало точки
    if (input.type === "password") {
      input.type = "text";
      const tgl = input.parentNode && input.parentNode.querySelector(".password-toggle");
      if (tgl) { tgl.textContent = "◎"; tgl.title = "Скрыть пароль"; }
    }
    secretMarkRevealed(input);
    Store.set(originalKey(input.name), value);
    Store.set(originalPresentKey(input.name), "1");
    if (Store.get(envKey(input.name)) === null) Store.set(envKey(input.name), value);
    hydrateAfterReveal(input);
    if (typeof refreshAllBadges === "function") refreshAllBadges();
  } catch (e) {
    console.warn("reveal failed:", e);
  } finally {
    delete input.dataset.secretBusy;
  }
}

// Составные редакторы (SOCKS, mixed-user, headers) держат значение в скрытом
// input и раскладывают его по под-полям. После раскрытия раскладываем заново.
function hydrateAfterReveal(input) {
  const socksRow = input.closest ? input.closest(".socks-row") : null;
  if (socksRow) {
    const map = {};
    input.value.split("#").forEach((pair) => {
      if (!pair) return;
      const pos = pair.indexOf("=");
      if (pos < 0) return;
      map[pair.slice(0, pos)] = pair.slice(pos + 1);
    });
    const set = (sel, v) => { const el = socksRow.querySelector(sel); if (el) el.value = v || ""; };
    set(".socks-server", map.server);
    set(".socks-port", map.port);
    set(".socks-username", map.username);
    set(".socks-password", map.password);
    set(".socks-fingerprint", map.fingerprint);
    const ipv = socksRow.querySelector(".socks-ip-version");
    if (ipv) ipv.value = map["ip-version"] || "";
    const check = (sel, v) => { const el = socksRow.querySelector(sel); if (el) el.checked = v; };
    check(".socks-tls", map.tls === "true");
    check(".socks-skip-cert-verify", map["skip-cert-verify"] === "true");
    check(".socks-udp", map.udp !== "false");
    return;
  }
  if (input.hasAttribute("data-mixed-user-value")) {
    const row = input.closest(".mixed-user-row");
    if (!row) return;
    const parts = splitMixedUserValue(input.value);
    const u = row.querySelector(".mixed-user-name");
    const p = row.querySelector(".mixed-user-pass");
    if (u) u.value = parts.username || "";
    if (p) p.value = parts.password || "";
    return;
  }
  if (input.classList.contains("sub-link-headers-value")) {
    const editor = input.closest(".headers-editor");
    if (!editor) return;
    const rows = editor.querySelector(".headers-rows");
    if (rows) rows.innerHTML = "";
    const current = input.value.trim();
    if (current) {
      current.split("#").forEach((item) => {
        const pair = splitHeaderItem(item);
        addHeadersRow(editor, pair.key, pair.value);
      });
    } else {
      addHeadersRow(editor, "", "");
    }
  }
}

// Составную строку нельзя редактировать в замаскированном виде: сериализатор
// собрал бы env из пустых под-полей и затёр реальное значение. Поэтому первый
// же клик внутрь такой строки раскрывает её автоматически.
function initSecretAutoReveal() {
  document.addEventListener("focusin", (e) => {
    const scope = e.target.closest
      ? e.target.closest(".socks-row, .mixed-user-row, .headers-editor")
      : null;
    if (!scope) return;
    const hidden = scope.querySelector('[data-secret-hidden="1"]');
    if (hidden) revealSecret(hidden);
  });
}

function fieldStatusText(el) {
  const box = el.closest(".field, .toggle") || el.closest(".env-row");
  const status = box && box.querySelector(":scope > .field-meta > i, :scope > i");
  return status ? status.textContent.trim() : "";
}

function serverHasEnv(el, fromDraft, serverValue) {
  if (fromDraft) return false;
  const status = fieldStatusText(el);
  if (status) return status !== "default";
  return serverValue !== "";
}

function originalWasPresent(name) {
  const flag = Store.get(originalPresentKey(name));
  if (flag !== null) return flag === "1";
  return false;
}

function wireFieldEvents(root) {
  // `el.dataset.fromDraft="true"` is set by restoreMissingIndexedRows so we
  // don't overwrite the stored original (which represents what the SERVER
  // actually had) with a user-typed draft value.
  const revealQueue = [];
  root.querySelectorAll("input[name], textarea[name], select[name]").forEach((el) => {
    if (isSecretHidden(el)) {
      // Сервер значение не прислал. Оно есть — просто скрыто.
      Store.set(originalPresentKey(el.name), "1");
      Store.set(pageKey(el.name), location.pathname);
      const draftValue = Store.get(envKey(el.name));
      if (draftValue !== null && draftValue !== "") {
        // В черновике лежит своя версия — показываем её, а настоящее значение
        // догружаем пакетом, чтобы дифф «изменено/не изменено» был точным.
        setFieldValue(el, draftValue);
        secretMarkRevealed(el);
        if (Store.get(originalKey(el.name)) === null) Store.set(originalKey(el.name), SECRET_UNKNOWN);
        revealQueue.push(el.name);
        hydrateAfterReveal(el);
      }
      el.addEventListener("input", () => rememberField(el));
      el.addEventListener("change", () => rememberField(el));
      return;
    }
    const serverValue = fieldValue(el);
    const fromDraft = el.dataset.fromDraft === "true";
    const presentOnServer = serverHasEnv(el, fromDraft, serverValue);
    const storedOriginal = Store.get(originalKey(el.name));
    if (storedOriginal === null) {
      // First time we see this name. For draft-restored inputs the server
      // never had this env, so original should remain "" (empty).
      Store.set(originalKey(el.name), fromDraft ? "" : serverValue);
      if (!fromDraft) Store.set(envKey(el.name), serverValue);
    } else if (!fromDraft && serverValue !== "" && storedOriginal !== serverValue) {
      // Server rendered a NEW value that differs from what we'd seen before.
      // Update original; envKey will be re-saved from server unless user
      // had a draft.
      Store.set(originalKey(el.name), serverValue);
      if ((Store.get(envKey(el.name)) || "") === storedOriginal) {
        Store.set(envKey(el.name), serverValue);
      }
    }
    Store.set(originalPresentKey(el.name), presentOnServer ? "1" : "0");
    Store.set(pageKey(el.name), location.pathname);
    const saved = Store.get(envKey(el.name));
    if (saved !== null) setFieldValue(el, saved);
    el.addEventListener("input", () => rememberField(el));
    el.addEventListener("change", () => rememberField(el));
  });
  // Одним запросом уточняем настоящие значения тех секретов, по которым в
  // черновике уже есть правка: без этого дифф показывал бы «изменено» даже
  // когда пользователь вернул исходное значение.
  if (revealQueue.length) {
    fetchSecretValues(revealQueue)
      .then((values) => {
        Object.keys(values).forEach((name) => Store.set(originalKey(name), values[name]));
        if (typeof refreshAllBadges === "function") refreshAllBadges();
      })
      .catch((e) => console.warn("secret originals refresh failed:", e));
  }
}

function normalizeFieldMeta(root) {
  (root || document).querySelectorAll(".field, .toggle").forEach((box) => {
    const status = box.querySelector(":scope > i");
    const hint = box.querySelector(":scope > small");
    if (!status || status.closest(".field-meta")) return;
    const meta = document.createElement("div");
    meta.className = "field-meta";
    if (hint) meta.appendChild(hint);
    meta.appendChild(status);
    box.appendChild(meta);
  });
}

function commandFor(name, original, value, originalPresent) {
  const envListName = getEnvListName();
  const hasOriginal = originalPresent;
  const hasValue = value !== "";
  if (!hasOriginal && !hasValue) return "";
  if (!hasOriginal && value === defaultEnvValue(name)) return "";
  if (!hasOriginal && value === original) return "";
  if (hasOriginal && !hasValue) return `/container/envs/remove [find list="${envListName}" key="${name}"]`;
  if (!hasOriginal && hasValue) return `/container/envs/add list="${envListName}" key="${name}" value="${mtEscape(value)}"`;
  if (original !== value) return `/container/envs/set [find list="${envListName}" key="${name}"] value="${mtEscape(value)}"`;
  return "";
}

function defaultEnvValue(name) {
  if (/^SUB_LINK\d*_INTERVAL$/.test(name) || name === "SUB_LINK_INTERVAL") return "3600";
  if (/^ZAPRET_PACKETS\d*$/.test(name)) return "12";
  if (/^ZAPRET2_PACKETS\d*$/.test(name)) return "12";
  const defaults = {
    HEALTHCHECK_URL: "https://www.gstatic.com/generate_204",
    HEALTHCHECK_URL_STATUS: "204",
    HEALTHCHECK_URL_BYEDPI: "https://www.facebook.com",
    HEALTHCHECK_URL_STATUS_BYEDPI: "200"
  };
  return Object.prototype.hasOwnProperty.call(defaults, name) ? defaults[name] : null;
}

function currentCommandNames() {
  const names = new Set();
  document.querySelectorAll("#envForm input[name], #envForm textarea[name], #envForm select[name]").forEach((el) => {
    if (el.name) names.add(el.name);
  });
  for (const key of Store.keys()) {
    if (!key || !key.startsWith("mihomo-env:")) continue;
    const name = key.slice("mihomo-env:".length);
    const value = Store.get(key) || "";
    const original = Store.get(originalKey(name)) || "";
    const present = originalWasPresent(name);
    if (value !== original || (present && value === "") || (!present && value !== "" && value !== defaultEnvValue(name))) {
      names.add(name);
    }
  }
  return [...names].filter((name) => /^[A-Z0-9_]+$/.test(name)).sort();
}

async function refreshOriginalsFromServer(names) {
  if (!names || !names.length || typeof fetch !== "function") return false;
  try {
    const res = await fetch("/cgi-bin/env-state", {
      method: "POST",
      headers: {"Content-Type": "text/plain; charset=UTF-8"},
      body: names.join("\n")
    });
    if (!res.ok) throw new Error("HTTP " + res.status);
    const data = await res.json();
    const env = data && data.env ? data.env : {};
    names.forEach((name) => {
      if (!Object.prototype.hasOwnProperty.call(env, name)) return;
      const item = env[name] || {};
      const present = !!item.present;
      Store.set(originalPresentKey(name), present ? "1" : "0");
      if (!present) return;
      // Секрет без reveal=1 приходит без значения. Ставить "" нельзя — дифф
      // решил бы, что env опустел, и сгенерировал бы envs/remove.
      if (item.secret && item.value === undefined) {
        if (Store.get(originalKey(name)) === null) Store.set(originalKey(name), SECRET_UNKNOWN);
        return;
      }
      Store.set(originalKey(name), String(item.value || ""));
    });
    return true;
  } catch (e) {
    console.warn("env-state refresh failed:", e);
    return false;
  }
}

function collectPageCommands() {
  const fields = [...document.querySelectorAll("#envForm input[name], #envForm textarea[name], #envForm select[name]")];
  const commands = [];
  const seen = new Set();
  fields.forEach((el) => {
    if (seen.has(el.name)) return;
    seen.add(el.name);
    // Замаскированный секрет: значение на сервере есть, в поле пусто, потому
    // что его не раскрывали. Пустое поле здесь НЕ означает «удалить env».
    if (isSecretHidden(el)) return;
    rememberField(el);
    const original = Store.get(originalKey(el.name)) || "";
    const originalPresent = originalWasPresent(el.name);
    const value = fieldValue(el);
    const cmd = commandFor(el.name, original, value, originalPresent);
    if (cmd) commands.push(cmd);
  });
  return commands.concat(routerCommandsFor([...seen].map((name) => {
    const el = document.querySelector('#envForm [name="' + name + '"]');
    return { name, original: Store.get(originalKey(name)) || "", value: el ? fieldValue(el) : "" };
  })));
}

function collectAllCommands() {
  const commands = [];
  const names = [];
  for (const key of Store.keys()) {
    if (key && key.startsWith("mihomo-env:")) names.push(key.slice("mihomo-env:".length));
  }
  names.sort().forEach((name) => {
    const original = Store.get(originalKey(name)) || "";
    const originalPresent = originalWasPresent(name);
    const value = Store.get(envKey(name)) || "";
    const cmd = commandFor(name, original, value, originalPresent);
    if (cmd) commands.push(cmd);
  });
  return commands.concat(routerCommandsFor(names.map((name) => ({
    name, original: Store.get(originalKey(name)) || "", value: Store.get(envKey(name)) || "",
  }))));
}

// ---- Команды для самого роутера: /ip dns static и address-list ----
// Домены групп (*_SUFFIX, *_DOMAIN) и правил RULES, которые не идут в DIRECT,
// роутер должен отправлять в mihomo: для них нужна запись FWD с address-list,
// как в раскатке. IP групп (*_IPCIDR) попадают в address-list напрямую.
// Адреса клиентов (*_SRCIPCIDR, SRC-IP-CIDR) идут в свой address-list: весь
// TCP и UDP этих устройств mangle отправляет в контейнер, а там его разводит
// правило SRC-IP-CIDR. Локальные сети, мультикаст и broadcast выше
// принимаются accept'ом и остаются на роутере.
// Команды считаются по разнице env «было → стало», а не по логу: домен
// убирается с роутера, только если его больше нет ни в одной группе и правиле.
const RouterNames = {
  fwd: "MihomoProxyRoS",
  list: "MihomoProxyRoS",
  loaded: false,
  async load() {
    if (this.loaded) return;
    this.loaded = true;
    try {
      const data = await (await fetch("/cgi-bin/panel-data?name=routeros", { cache: "no-store" })).json();
      if (data && typeof data.fwd === "string" && data.fwd.trim()) this.fwd = data.fwd.trim();
      if (data && typeof data.list === "string" && data.list.trim()) this.list = data.list.trim();
    } catch (e) { /* без файла остаются имена раскатки */ }
  },
  save() {
    fetch("/cgi-bin/panel-data?name=routeros", {
      method: "POST", headers: { "Content-Type": "application/json", "X-Requested-With": "mihomo-ui" },
      body: JSON.stringify({ fwd: this.fwd, list: this.list }),
    }).catch(() => {});
  },
};

function routerItemsOf(env) {
  // name → { domains: Map(domain → {exact, group}), ips: Map(cidr → group),
  // srcs: Map(cidr → group) } по всем группам из GROUP и правилам RULES*, кроме DIRECT.
  const domains = new Map();
  const ips = new Map();
  const srcs = new Map();
  const groups = String(env.get("GROUP") || "").split(",").map((g) => g.trim()).filter(Boolean);
  groups.forEach((g) => {
    const prefix = groupEnvPrefix(g);
    splitList(env.get(prefix + "_SUFFIX")).forEach((d) => { if (!domains.has(d)) domains.set(d, { exact: false, group: g }); });
    splitList(env.get(prefix + "_DOMAIN")).forEach((d) => { if (!domains.has(d)) domains.set(d, { exact: true, group: g }); });
    splitList(env.get(prefix + "_IPCIDR")).forEach((ip) => { if (!ips.has(ip)) ips.set(ip, g); });
    splitList(env.get(prefix + "_SRCIPCIDR")).forEach((ip) => { if (!srcs.has(ip)) srcs.set(ip, g); });
  });
  for (const [name, value] of env) {
    if (!/^RULES[0-9]+$/.test(name)) continue;
    String(value || "").split(";").forEach((line) => {
      const parts = line.split(",").map((p) => p.trim());
      if (parts.length < 3 || /^DIRECT$/i.test(parts[2])) return;
      const type = parts[0].toUpperCase();
      if (type === "DOMAIN-SUFFIX" && !domains.has(parts[1])) domains.set(parts[1], { exact: false, group: parts[2] });
      else if (type === "DOMAIN" && !domains.has(parts[1])) domains.set(parts[1], { exact: true, group: parts[2] });
      else if (type === "IP-CIDR" && !ips.has(parts[1])) ips.set(parts[1], parts[2]);
      else if (type === "SRC-IP-CIDR" && !srcs.has(parts[1])) srcs.set(parts[1], parts[2]);
    });
  }
  return { domains, ips, srcs };
}

function routerCommandsFor(pairs) {
  const changed = pairs.filter((p) => p.name === "GROUP" || /^RULES[0-9]+$/.test(p.name) || /_(SUFFIX|DOMAIN|IPCIDR|SRCIPCIDR)$/.test(p.name));
  if (!changed.length) return [];
  const now = previewEnvMap();
  const was = new Map(now);
  changed.forEach((p) => {
    now.set(p.name, p.value);
    if (p.original === "" && !originalWasPresent(p.name)) was.delete(p.name); else was.set(p.name, p.original);
  });
  const a = routerItemsOf(was);
  const b = routerItemsOf(now);
  const q = (s) => '"' + String(s).replace(/(["\\$])/g, "\\$1") + '"';
  const fwd = q(RouterNames.fwd);
  const list = q(RouterNames.list);
  const addr = (ip) => ip.replace(/\/32$/, "");
  const out = [];
  for (const [d, info] of b.domains) {
    if (a.domains.has(d)) continue;
    out.push(":if ([:len [/ip dns static find name=" + q(d) + " type=FWD]] = 0) do={/ip dns static add name=" + q(d) +
      " type=FWD forward-to=" + fwd + " address-list=" + list + (info.exact ? "" : " match-subdomain=yes") + " comment=" + q(info.group) + "}");
  }
  for (const d of a.domains.keys()) {
    if (!b.domains.has(d)) out.push("/ip dns static remove [find name=" + q(d) + " type=FWD forward-to=" + fwd + "]");
  }
  for (const [ip, group] of b.ips) {
    if (a.ips.has(ip)) continue;
    out.push(":if ([:len [/ip firewall address-list find list=" + list + " address=" + q(addr(ip)) + "]] = 0) do={/ip firewall address-list add list=" +
      list + " address=" + q(addr(ip)) + " comment=" + q(group) + "}");
  }
  for (const ip of a.ips.keys()) {
    if (!b.ips.has(ip)) out.push("/ip firewall address-list remove [find list=" + list + " address=" + q(addr(ip)) + "]");
  }
  out.push(...routerSrcCommands(a.srcs, b.srcs, q, addr));
  // Каждая команда в :do {} on-error={}: при вставке скриптом одна ошибка
  // (имя уже занято, другая запись с тем же именем) не остановит остальные.
  return out.length ? ["", "# DNS и address-list роутера (forward-to=" + RouterNames.fwd + ", address-list=" + RouterNames.list + ")"]
    .concat(out.map((c) => ":do {" + c + "} on-error={}")) : [];
}

// Локальные подсети для устройств из *_SRCIPCIDR: в таблице MihomoProxyRoS
// частные сети в blackhole, так что без accept'а перед пометкой LAN была бы
// недоступна. Мультикаст и broadcast отсекает dst-address-type, адреса
// роутера — dst-address-type=!local в самих правилах пометки.
const ROUTER_SRC_BYPASS = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "169.254.0.0/16"];

function routerSrcCommands(was, now, q, addr) {
  const srcList = q(RouterNames.list + "_src");
  const bypass = q(RouterNames.list + "_local");
  const out = [];
  let added = false;
  for (const [ip, group] of now) {
    if (was.has(ip)) continue;
    added = true;
    out.push(":if ([:len [/ip firewall address-list find list=" + srcList + " address=" + q(addr(ip)) + "]] = 0) do={/ip firewall address-list add list=" +
      srcList + " address=" + q(addr(ip)) + " comment=" + q(group) + "}");
  }
  for (const ip of was.keys()) {
    if (!now.has(ip)) out.push("/ip firewall address-list remove [find list=" + srcList + " address=" + q(addr(ip)) + "]");
  }
  if (added) {
    ROUTER_SRC_BYPASS.forEach((ip) => out.push(":if ([:len [/ip firewall address-list find list=" + bypass + " address=" + q(ip) +
      "]] = 0) do={/ip firewall address-list add list=" + bypass + " address=" + q(ip) + " comment=\"MihomoSrc\"}"));
    // Все правила встают перед mark-routing раскатки в порядке добавления:
    // сначала два accept'а, затем пометка, а дальше пакет ведёт уже
    // существующая цепочка. Метку соединения берём у правила раскатки. ICMP
    // в контейнер не идёт, поэтому TCP и UDP отдельными правилами.
    const base = "/ip firewall mangle add chain=prerouting in-interface-list=LAN connection-mark=no-mark connection-state=new src-address-list=" + srcList;
    out.push(":local r [/ip firewall mangle find comment=\"RoutingToMihomo1\"]; :local c [/ip firewall mangle find comment=\"MarkConnAddressList\"]; " +
      ":if ([:len $r] = 0 or [:len $c] = 0) do={:put \"MihomoSrc: no RoutingToMihomo1/MarkConnAddressList mangle rules from the installer, add the mangle by hand\"} else={" +
      ":local m [/ip firewall mangle get [:pick $c 0] new-connection-mark]; :local b [:pick $r 0]; " +
      ":if ([:len [/ip firewall mangle find comment=\"MihomoSrc_local\"]] = 0) do={" + base + " action=accept dst-address-list=" + bypass +
      " comment=\"MihomoSrc_local\" place-before=$b}; " +
      ":if ([:len [/ip firewall mangle find comment=\"MihomoSrc_bcast\"]] = 0) do={" + base + " action=accept dst-address-type=broadcast,multicast" +
      " comment=\"MihomoSrc_bcast\" place-before=$b}; " +
      ":foreach p in={\"tcp\";\"udp\"} do={:if ([:len [/ip firewall mangle find comment=\"SrcMarkConnAddressList\" protocol=$p]] = 0) do={" + base +
      " action=mark-connection dst-address-type=!local protocol=$p new-connection-mark=$m comment=\"SrcMarkConnAddressList\" place-before=$b}}}");
  } else if (was.size && !now.size) {
    out.push("/ip firewall mangle remove [find comment=\"MihomoSrc_local\" or comment=\"MihomoSrc_bcast\" or comment=\"SrcMarkConnAddressList\"]");
    out.push("/ip firewall address-list remove [find list=" + bypass + " comment=\"MihomoSrc\"]");
  }
  return out;
}

function formatCommands(title, commands) {
  let text = "# " + title + "\n";
  text += "# container=\"" + containerName + "\" env-list=\"" + getEnvListName() + "\"\n\n";
  text += commands.length ? commands.join("\n") : "# Нет изменений.";
  text += "\n\n/container/stop [find where name=\"" + containerName + "\"]\n";
  text += ":delay 5s\n";
  text += "/container/start [find where name=\"" + containerName + "\"]\n";
  return text;
}

function currentPageId() {
  return (document.body && document.body.dataset.page) || location.pathname.replace(/^.*\/|\.html$/g, "") || "";
}

function activePageTabId() {
  const active = document.querySelector(".page-tabs .page-tab.active");
  return active ? active.dataset.tab || "" : "";
}

function commandUiAllowed() {
  const page = currentPageId();
  if (page === "tools" || page === "yaml") return false;
  const tab = activePageTabId();
  if (page === "dpi" && (tab === "byedpicheck" || tab === "blockcheck" || tab === "blockcheck2")) return false;
  return true;
}

function updateCommandVisibility() {
  const allowed = commandUiAllowed();
  document.querySelectorAll(".command-trigger").forEach((el) => { el.hidden = !allowed; });
  const bottomSubmit = document.querySelector(".bottom-submit");
  if (bottomSubmit) bottomSubmit.hidden = !allowed;
  const panel = document.getElementById("commands");
  if (panel && !allowed) panel.hidden = true;
  if (allowed && panel && panel.hidden) restoreLastCommands();
}

// ===== Экран команд: что изменится на роутере =====
// Раньше человек видел только сырые команды RouterOS и вставлял в терминал то,
// чего толком не прочитал. Список сверху говорит то же самое по-человечески.

// Та же граница секретов, что is_secret_env в cgi-bin/index.sh: ссылки,
// подписки, логины и заголовки в списке не показываем открытым текстом.
function isSecretEnvName(name) {
  if (name === "UI_SECRET" || /_HEADERS$/.test(name)) return true;
  return /^(SUB_LINK|MIXED_IN_USER|SOCKS|LINK)\d*$/.test(name);
}

function describeEnvValue(name, value) {
  if (value === "") return "пусто";
  if (isSecretEnvName(name)) return "скрыто, " + value.length + " симв.";
  return value.length > 90 ? value.slice(0, 87) + "…" : value;
}

function pendingChanges() {
  return pendingChangeNames().sort().map((name) => {
    const value = Store.get(envKey(name)) || "";
    const original = Store.get(originalKey(name)) || "";
    const present = originalWasPresent(name);
    let kind = "set";
    if (!present) kind = "add";
    else if (value === "") kind = "remove";
    return { name, kind, from: present ? original : "", to: value };
  });
}

function fileChangesHtml() {
  const files = typeof LiveFiles !== "undefined" ? LiveFiles.changes() : [];
  if (!files.length) return "";
  const kind = { new: "добавлен", changed: "изменён", removed: "удалён" };
  const rows = files.map((f) =>
    '<li class="change change-file change-' + (f.kind === "removed" ? "remove" : f.kind === "new" ? "add" : "set") + '">' +
    '<span class="change-kind">файл ' + kind[f.kind] + "</span>" +
    '<code class="change-name">' + escapeAttr(f.file) + "</code>" +
    '<span class="change-value">' + escapeAttr(FILE_TYPE_LABEL[f.type] || f.type) + "</span></li>").join("");
  return '<p class="changes-summary">Файлы на диске уже изменены, но контейнер прочитает их только при запуске — перезапуск входит в команды ниже.</p>' +
    '<ul class="changes">' + rows + "</ul>";
}

function renderChangesList() {
  const box = document.getElementById("commandsChanges");
  if (!box) return;
  const changes = pendingChanges();
  const filesHtml = fileChangesHtml();
  if (!changes.length) {
    box.innerHTML = filesHtml
      ? '<p class="changes-empty">Переменные не менялись.</p>' + filesHtml
      : '<p class="changes-empty">Изменений нет — на роутере уже то же самое, что в панели.</p>';
    return;
  }
  const label = { add: "добавится", set: "изменится", remove: "удалится" };
  const counts = { add: 0, set: 0, remove: 0 };
  changes.forEach((c) => { counts[c.kind]++; });
  const summary = ["add", "set", "remove"].filter((k) => counts[k])
    .map((k) => label[k] + ": " + counts[k]).join(" · ");
  const rows = changes.map((c) => {
    const secret = isSecretEnvName(c.name);
    const from = c.kind === "add" ? "" :
      '<span class="change-from">' + escapeAttr(describeEnvValue(c.name, c.from)) + "</span> → ";
    const to = c.kind === "remove" ? '<span class="change-to">удалить</span>' :
      '<span class="change-to">' + escapeAttr(describeEnvValue(c.name, c.to)) + "</span>";
    return '<li class="change change-' + c.kind + (secret ? " change-secret" : "") + '">' +
      '<span class="change-kind">' + label[c.kind] + "</span>" +
      '<code class="change-name">' + escapeAttr(c.name) + "</code>" +
      '<span class="change-value">' + from + to + "</span></li>";
  }).join("");
  box.innerHTML = '<p class="changes-summary">' + summary + "</p><ul class=\"changes\">" + rows + "</ul>" + filesHtml;
}

function quickSiteRosInit() {
  const fwd = document.getElementById("quickSiteFwd");
  const list = document.getElementById("quickSiteAddrList");
  const summary = document.getElementById("quickSiteRosSummary");
  const show = () => {
    if (fwd) fwd.value = RouterNames.fwd === "MihomoProxyRoS" ? "" : RouterNames.fwd;
    if (list) list.value = RouterNames.list === "MihomoProxyRoS" ? "" : RouterNames.list;
    if (summary) summary.textContent = RouterNames.fwd === RouterNames.list ? RouterNames.fwd : RouterNames.fwd + " / " + RouterNames.list;
  };
  RouterNames.load().then(show);
  QuickRecent.load().then(quickRecentRender);
  const onChange = () => {
    RouterNames.fwd = (fwd?.value || "").trim() || "MihomoProxyRoS";
    RouterNames.list = (list?.value || "").trim() || "MihomoProxyRoS";
    RouterNames.save();
    show();
  };
  fwd?.addEventListener("change", onChange);
  list?.addEventListener("change", onChange);
  document.getElementById("quickSiteRecent")?.addEventListener("click", (e) => {
    const li = e.target.closest("li[data-i]");
    if (!li) return;
    const entry = QuickRecent.items.slice().reverse()[Number(li.dataset.i)];
    if (!entry) return;
    if (e.target.closest(".quick-site-recent-del")) quickRecentDelete(entry);
    else if (e.target.closest(".quick-site-recent-forget")) { QuickRecent.drop(entry); quickRecentRender(); }
  });
}

async function generateCommands() {
  if (!commandUiAllowed()) {
    updateCommandVisibility();
    return;
  }
  syncDnsPolicy();
  syncWgDst();
  syncMixedUsers();
  Store.set("mihomo-command-env-list", getEnvListName());
  await refreshOriginalsFromServer(currentCommandNames());
  await LiveFiles.loadAll().catch(() => null);
  await RouterNames.load();
  const pageCommands = collectPageCommands();
  const allCommands = collectAllCommands();
  const pageText = formatCommands("Команды для текущей страницы", pageCommands);
  // Без правок env команды всё равно нужны, если менялись файлы: их подхватит
  // только перезапуск, который и так стоит в конце.
  const allTitle = !allCommands.length && LiveFiles.changes().length
    ? "Переменные не менялись — перезапуск подхватит изменённые файлы"
    : "Суммарные команды для всех измененных env";
  const allText = formatCommands(allTitle, allCommands);
  document.getElementById("commandsText").value = pageText;
  document.getElementById("commandsAllText").value = allText;
  Store.set("mihomo-last-commands-page", pageText);
  Store.set("mihomo-last-commands-all", allText);
  Store.set("mihomo-last-commands-at", new Date().toISOString());
  renderChangesList();
  document.getElementById("commands").hidden = false;
  document.getElementById("commands").scrollIntoView({behavior: "smooth", block: "start"});
}

function restoreLastCommands() {
  if (!commandUiAllowed()) {
    updateCommandVisibility();
    return;
  }
  const panel = document.getElementById("commands");
  const pageEl = document.getElementById("commandsText");
  const allEl = document.getElementById("commandsAllText");
  if (!panel || !pageEl || !allEl) return;
  const pageText = Store.get("mihomo-last-commands-page") || "";
  const allText = Store.get("mihomo-last-commands-all") || "";
  if (!pageText && !allText) return;
  pageEl.value = pageText;
  allEl.value = allText;
  renderChangesList();
  panel.hidden = false;
}

function forgetLastCommands() {
  ["mihomo-last-commands-page", "mihomo-last-commands-all", "mihomo-last-commands-at"]
    .forEach((k) => Store.remove(k));
}

function hideCommands() {
  const panel = document.getElementById("commands");
  if (panel) panel.hidden = true;
  forgetLastCommands();
}

function copyText(text, fallbackEl) {
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).catch(() => {
      if (fallbackEl) { fallbackEl.focus(); fallbackEl.select(); }
      document.execCommand("copy");
    });
  } else {
    if (fallbackEl) { fallbackEl.focus(); fallbackEl.select(); }
    document.execCommand("copy");
  }
}

function copyCommands() {
  const el = document.getElementById("commandsAllText");
  copyText(el ? el.value : "", el);
}

function initToolsPage() {
  document.querySelectorAll(".tools-list [data-tool-tab]").forEach((btn) => {
    btn.addEventListener("click", () => switchToolPane(btn.dataset.toolTab));
  });
  toolRestoreInputs();
  [
    ["toolB64Plain", toolBase64Encode],
    ["toolB64Input", toolBase64Decode],
    ["toolMrsUrl", () => {}],
    ["toolMrsBehavior", () => {}],
    ["toolRegexSource", toolRegexTest],
    ["toolRegexText", toolRegexTest],
    ["toolHappInput", toolHappInspect],
    ["toolVanyaInput", toolVanyaBuild],
    ["toolVanyaDomain", toolVanyaBuild],
    ["toolHttpUrl", () => {}],
    ["toolHttpMethod", () => {}],
    ["toolHttpBody", () => {}],
    ["toolX2mSub", () => toolX2mBuild(true)],
    ["toolX2mEndpoint", () => toolX2mBuild(true)],
    ["toolX2mFormat", () => toolX2mBuild(true)],
    ["toolX2mResolve", () => toolX2mBuild(true)],
    ["toolAuthUser", () => {}]
  ].forEach(([id, fn]) => {
    const el = document.getElementById(id);
    if (!el) return;
    el.addEventListener("input", () => {
      toolSaveInput(el);
      fn();
    });
  });
  const xrayJson = document.getElementById("toolXrayJson");
  if (xrayJson) {
    xrayJson.addEventListener("input", () => {
      toolSaveInput(xrayJson);
      toolSetStatus("toolXrayStatus", "JSON изменён, нажмите «Конвертировать».", true);
    });
  }
  toolBase64Encode();
  toolBase64Decode();
  toolRegexTest();
  toolSetStatus("toolXrayStatus", xrayJson && xrayJson.value.trim() ? "JSON загружен, нажмите «Конвертировать»." : "", true);
  toolHappInspect();
  toolVanyaBuild();
  toolVanyaRestore();
  toolHttpInit();
  toolX2mInit();
  const authPass = document.getElementById("toolAuthPass");
  if (authPass) {
    authPass.addEventListener("keydown", (e) => {
      if (e.key === "Enter") { e.preventDefault(); toolAuthHash(); }
    });
  }
}

// --- Инструменты → Пароль вебки ---
// Пароль уходит на /cgi-bin/gen-hash сырым телом и нигде не сохраняется:
// ни в env, ни в черновике, ни в localStorage (см. toolSaveInput).
async function toolAuthHash() {
  const passEl = document.getElementById("toolAuthPass");
  const userEl = document.getElementById("toolAuthUser");
  const outEl = document.getElementById("toolAuthHashOut");
  const cmdEl = document.getElementById("toolAuthCommands");
  const pass = passEl ? passEl.value : "";
  const user = ((userEl ? userEl.value : "") || "admin").trim();
  if (!pass) {
    toolSetStatus("toolAuthStatus", "Введите пароль.", false);
    return;
  }
  toolSetStatus("toolAuthStatus", "Считаю хеш...", true);
  try {
    const res = await fetch("/cgi-bin/gen-hash", {
      method: "POST",
      headers: { "Content-Type": "text/plain; charset=UTF-8" },
      body: pass
    });
    const data = await res.json();
    if (!data || !data.ok) throw new Error((data && data.error) || "HTTP " + res.status);
    if (outEl) outEl.value = data.hash;
    if (cmdEl) cmdEl.value = await toolAuthBuildCommands(user, data.hash);
    toolSetStatus("toolAuthStatus", "Готово. Скопируйте команды и выполните их в терминале RouterOS.", true);
  } catch (e) {
    if (outEl) outEl.value = "";
    if (cmdEl) cmdEl.value = "";
    toolSetStatus("toolAuthStatus", "Не удалось: " + e.message, false);
  }
}

async function toolAuthBuildCommands(user, hash) {
  // present=true → env уже есть, нужен set; иначе add. Значения хеша сервер
  // не отдаёт, нам достаточно факта наличия.
  let present = { BASIC_AUTH_USER: false, BASIC_AUTH_HASH: false };
  try {
    const res = await fetch("/cgi-bin/env-state", {
      method: "POST",
      headers: { "Content-Type": "text/plain; charset=UTF-8" },
      body: "BASIC_AUTH_USER\nBASIC_AUTH_HASH"
    });
    const data = await res.json();
    const env = (data && data.env) || {};
    present.BASIC_AUTH_USER = !!(env.BASIC_AUTH_USER && env.BASIC_AUTH_USER.present);
    present.BASIC_AUTH_HASH = !!(env.BASIC_AUTH_HASH && env.BASIC_AUTH_HASH.present);
  } catch (e) { /* нет ответа — считаем что env ещё нет, add отработает */ }
  const list = getEnvListName();
  const line = (key, value) => present[key]
    ? `/container/envs/set [find list="${list}" key="${key}"] value="${mtEscape(value)}"`
    : `/container/envs/add list="${list}" key="${key}" value="${mtEscape(value)}"`;
  return formatCommands("Пароль веб-панели", [line("BASIC_AUTH_USER", user), line("BASIC_AUTH_HASH", hash)]);
}

function switchToolPane(id) {
  document.querySelectorAll(".tools-list [data-tool-tab]").forEach((btn) => {
    btn.classList.toggle("active", btn.dataset.toolTab === id);
  });
  document.querySelectorAll(".tool-pane").forEach((pane) => {
    const active = pane.dataset.toolPane === id;
    pane.classList.toggle("active", active);
    pane.hidden = !active;
  });
}

function toolSetStatus(id, text, ok) {
  const el = document.getElementById(id);
  if (!el) return;
  el.textContent = text || "";
  el.classList.toggle("tool-status-ok", !!ok);
  el.classList.toggle("tool-status-bad", !!text && !ok);
}

function toolStorageKey(id) {
  return `mihomo-tool:${id}`;
}

function toolSaveInput(el) {
  if (!el || !el.id || el.readOnly) return;
  // Пароли не персистим никогда — ни в память, ни на диск, ни в черновик.
  if (el.type === "password") return;
  try {
    Store.set(toolStorageKey(el.id), el.type === "checkbox" ? (el.checked ? "1" : "0") : el.value);
    draftSaveDebounced();
  } catch (e) {}
}

function toolRestoreInputs() {
  document.querySelectorAll(".tool-pane input[id], .tool-pane textarea[id], .tool-pane select[id]").forEach((el) => {
    if (el.readOnly || el.type === "password") return;
    try {
      const key = toolStorageKey(el.id);
      if (!Store.get(key)) return;
      if (el.type === "checkbox") el.checked = Store.get(key) === "1";
      else el.value = Store.get(key);
    } catch (e) {}
  });
}

function toolPersistReadonly(id) {
  const el = document.getElementById(id);
  if (!el) return;
  try { Store.set(toolStorageKey(id), el.value); } catch (e) {}
}

function toolRestoreReadonly(id) {
  const el = document.getElementById(id);
  if (!el) return;
  try {
    const v = Store.get(toolStorageKey(id));
    if (v !== null) el.value = v;
  } catch (e) {}
}

function toolVanyaPersist() {
  ["toolVanyaSs", "toolVanyaYaml", "toolVanyaResponse"].forEach(toolPersistReadonly);
}

function toolVanyaRestore() {
  ["toolVanyaSs", "toolVanyaYaml", "toolVanyaResponse"].forEach(toolRestoreReadonly);
}

function toolUtf8ToBase64(text) {
  let bin = "";
  for (const b of new TextEncoder().encode(text)) bin += String.fromCharCode(b);
  return btoa(bin);
}

function toolBase64ToUtf8(text) {
  let s = String(text || "").trim().replace(/\s+/g, "").replace(/-/g, "+").replace(/_/g, "/");
  while (s.length % 4) s += "=";
  const bin = atob(s);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return new TextDecoder("utf-8", { fatal: false }).decode(bytes);
}

function toolBase64Encode() {
  const src = document.getElementById("toolB64Plain");
  const out = document.getElementById("toolB64Encoded");
  try {
    if (out) out.value = toolUtf8ToBase64(src ? src.value : "");
  } catch (e) {
    if (out) out.value = "";
  }
}

function toolBase64Decode() {
  const src = document.getElementById("toolB64Input");
  const out = document.getElementById("toolB64Decoded");
  try {
    if (out) out.value = toolBase64ToUtf8(src ? src.value : "");
    toolSetStatus("toolB64DecodeStatus", "Готово", true);
  } catch (e) {
    if (out) out.value = "";
    toolSetStatus("toolB64DecodeStatus", "Ошибка Base64: " + e.message, false);
  }
}

function toolMrsDecompile() {
  const url = (document.getElementById("toolMrsUrl")?.value || "").trim();
  const behavior = document.getElementById("toolMrsBehavior")?.value || "domain";
  const result = document.getElementById("toolMrsResult");
  if (!url) {
    toolSetStatus("toolMrsStatus", "Укажите URL MRS-файла.", false);
    return;
  }
  if (result) result.value = "";
  toolSetStatus("toolMrsStatus", "Скачиваю и декомпилирую...", true);
  const body = new URLSearchParams();
  body.set("url", url);
  body.set("behavior", behavior);
  fetch("/cgi-bin/mrs-decompile", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString()
  }).then((response) => response.text()).then((text) => {
    if (text.startsWith("ERROR: ")) {
      if (result) result.value = "";
      toolSetStatus("toolMrsStatus", text.slice(7).trim() || "Ошибка декомпиляции.", false);
      return;
    }
    if (result) result.value = text;
    const lines = text ? text.trimEnd().split("\n").length : 0;
    toolSetStatus("toolMrsStatus", `Готово: ${lines} правил.`, true);
  }).catch((error) => {
    if (result) result.value = "";
    toolSetStatus("toolMrsStatus", "Ошибка CGI: " + error.message, false);
  });
}

function toolParseRegex(src) {
  const raw = String(src || "").trim();
  if (!raw) return { pattern: "", flags: "" };
  if (raw[0] !== "/") return { pattern: raw, flags: "" };
  let escaped = false;
  let inClass = false;
  for (let i = 1; i < raw.length; i++) {
    const ch = raw[i];
    if (escaped) {
      escaped = false;
      continue;
    }
    if (ch === "\\") {
      escaped = true;
      continue;
    }
    if (ch === "[" && !inClass) {
      inClass = true;
      continue;
    }
    if (ch === "]" && inClass) {
      inClass = false;
      continue;
    }
    if (ch === "/" && !inClass) {
      return { pattern: raw.slice(1, i), flags: raw.slice(i + 1) };
    }
  }
  return { pattern: raw, flags: "" };
}

function toolCleanRegexFlags(flagsRaw) {
  const allowed = new Set("dgimsuvy".split(""));
  const out = [];
  for (const ch of String(flagsRaw || "")) {
    if (allowed.has(ch) && !out.includes(ch)) out.push(ch);
  }
  return out.join("");
}

function toolRegexTest() {
  const source = document.getElementById("toolRegexSource")?.value || "";
  const text = document.getElementById("toolRegexText")?.value || "";
  const rows = document.getElementById("toolRegexRows");
  try {
    const parsed = toolParseRegex(source);
    const flags = toolCleanRegexFlags(parsed.flags).replace(/g/g, "");
    if (!parsed.pattern) {
      if (rows) rows.innerHTML = "";
      toolSetStatus("toolRegexStatus", "Введите regex", true);
      return;
    }
    const re = new RegExp(parsed.pattern, flags);
    const lines = text.split(/\r?\n/);
    let matches = 0;
    const resultRows = [];
    lines.forEach((line, idx) => {
      const m = re.test(line);
      if (m) matches++;
      resultRows.push(`<div class="tool-regex-row ${m ? "match" : "no-match"}"><span>${m ? "СОВПАЛО" : "НЕ СОВПАЛО"}</span><code>${String(idx + 1).padStart(3, " ")}</code><pre>${escapeAttr(line)}</pre></div>`);
    });
    if (rows) rows.innerHTML = resultRows.join("");
    toolSetStatus("toolRegexStatus", `Совпадений: ${matches} / ${lines.length}`, true);
  } catch (e) {
    if (rows) rows.innerHTML = "";
    toolSetStatus("toolRegexStatus", "Ошибка regex: " + e.message, false);
  }
}

function toolCopy(id, btn) {
  const el = document.getElementById(id);
  copyText(el ? el.value : "", el);
  if (btn) {
    const old = btn.textContent;
    btn.textContent = "Скопировано";
    setTimeout(() => { btn.textContent = old; }, 900);
  }
}

function toolChunkShuffle(text, size, order) {
  const src = String(text || "");
  const out = [];
  for (let i = 0; i < src.length; i += size) {
    const part = src.slice(i, i + size);
    if (part.length < size) {
      out.push(part);
      continue;
    }
    out.push(order.map((idx) => part[idx] || "").join(""));
  }
  return out.join("");
}

function toolHappPrefixInfo(raw) {
  const clean = String(raw || "").trim();
  const noHash = clean.includes("#") ? clean.slice(0, clean.indexOf("#")) : clean;
  const prefixes = [
    { prefix: "happ://crypt5/", type: "CRYPTO5", mode: "CRYPTO_5", ordinal: 4 },
    { prefix: "happ://crypt4/", type: "CRYPTO4", mode: "RSA_4096_3", ordinal: 3 },
    { prefix: "happ://crypt3/", type: "CRYPTO3", mode: "RSA_4096_2", ordinal: 2 },
    { prefix: "happ://crypt2/", type: "CRYPTO2", mode: "RSA_4096", ordinal: 1 },
    { prefix: "happ://crypt/", type: "CRYPTO", mode: "RSA_1024", ordinal: 0 }
  ];
  const lower = noHash.toLowerCase();
  for (const item of prefixes) {
    if (lower.startsWith(item.prefix)) {
      return { ...item, payload: noHash.slice(item.prefix.length), input: clean };
    }
  }
  return { prefix: "", type: "", mode: "", ordinal: null, payload: noHash, input: clean };
}

function toolHappInspect() {
  const input = document.getElementById("toolHappInput")?.value || "";
  const payloadEl = document.getElementById("toolHappPayload");
  const diagEl = document.getElementById("toolHappDiag");
  const info = toolHappPrefixInfo(input);
  if (payloadEl) payloadEl.value = info.payload || "";
  if (!input.trim()) {
    if (diagEl) diagEl.value = "";
    toolSetStatus("toolHappStatus", "", true);
    return;
  }
  const lines = [];
  if (!info.prefix) {
    lines.push("Happ crypt prefix not detected.");
    lines.push("Supported prefixes: happ://crypt/, crypt2/, crypt3/, crypt4/, crypt5/.");
    lines.push("Payload is shown as raw input without wrapper.");
    if (diagEl) diagEl.value = lines.join("\n");
    toolSetStatus("toolHappStatus", "Не найден happ://crypt* prefix", false);
    return;
  }
  lines.push(`deeplink: ${info.type}`);
  lines.push(`mode: ${info.mode}`);
  lines.push(`native ordinal: ${info.ordinal}`);
  lines.push(`payload length: ${info.payload.length}`);
  lines.push("");
  if (info.type === "CRYPTO5") {
    const preNative = toolChunkShuffle(info.payload, 6, [1, 3, 5, 0, 2, 4]);
    lines.push("crypt5 Java pre-native transform:");
    lines.push("x10.m11827E(payload):");
    lines.push(preNative);
    lines.push("");
    lines.push("Then app calls ErrorCodeJNIWrapper.m10524c(transformed).");
    lines.push("Native result is transformed by x10.m11837k(each 2 chars swapped), then Base64-decoded as UTF-8.");
  } else {
    lines.push("Java call used by app:");
    lines.push(`ErrorCodeJNIWrapper.m10523b(${info.ordinal}, payload)`);
  }
  lines.push("");
  lines.push("Final decrypt is inside liberror-code.so; this browser tool prepares and identifies the payload, but does not emulate JNI.");
  if (diagEl) diagEl.value = lines.join("\n");
  toolSetStatus("toolHappStatus", `${info.type} / ${info.mode}`, true);
}

function toolVanyaNormalizeInput(raw, domainRaw) {
  const value = String(raw || "").trim();
  const domain = (String(domainRaw || "").trim() || "berezochka.ru").replace(/^https?:\/\//i, "").replace(/\/.*$/, "");
  if (!value) return { endpoint: "", diag: "", token: "" };
  let ssconf = value;
  if (/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{3,}$/i.test(value)) {
    ssconf = `ssconf://${domain}/vanya/${value}`;
  }
  if (!/^ssconf:\/\//i.test(ssconf)) throw new Error("ожидается ssconf://... или UUID token");
  const httpsUrl = "https://" + ssconf.replace(/^ssconf:\/\//i, "");
  const u = new URL(httpsUrl);
  const port = u.port || "443";
  const endpoint = `https://${u.hostname}:${port}${u.pathname}`;
  const hashParams = new URLSearchParams((u.hash || "").replace(/^#/, ""));
  const pathParts = u.pathname.split("/").filter(Boolean);
  const token = pathParts[0] === "vanya" ? (pathParts[1] || "") : "";
  const apiBase = `https://${u.hostname}`;
  const diag = [
    `ssconf: ${ssconf}`,
    `endpoint: ${endpoint}`,
    token ? `token: ${token}` : "token: not detected in /vanya/<token>",
    hashParams.get("certFp") ? `certFp: ${hashParams.get("certFp")}` : "",
    hashParams.get("httpMethod") ? `httpMethod: ${hashParams.get("httpMethod")}` : "",
    "",
    token ? `${apiBase}/app/v1/user/auth/lite?token=${encodeURIComponent(token)}` : "",
    token ? `${apiBase}/app/v1/user/info?token=${encodeURIComponent(token)}` : "",
    token ? `${apiBase}/app/v1/qr/${u.hostname}/${encodeURIComponent(token)}.png` : ""
  ].filter((line, idx, arr) => line || arr[idx - 1]).join("\n");
  return { endpoint, diag, token };
}

function toolVanyaBuild() {
  const input = document.getElementById("toolVanyaInput")?.value || "";
  const domain = document.getElementById("toolVanyaDomain")?.value || "";
  const endpointEl = document.getElementById("toolVanyaEndpoint");
  const diagEl = document.getElementById("toolVanyaDiag");
  const responseEl = document.getElementById("toolVanyaResponse");
  if (!input.trim()) {
    if (endpointEl) endpointEl.value = "";
    if (diagEl) diagEl.value = "";
    if (responseEl) responseEl.value = "";
    toolSetStatus("toolVanyaStatus", "", true);
    return null;
  }
  try {
    const data = toolVanyaNormalizeInput(input, domain);
    if (endpointEl) endpointEl.value = data.endpoint;
    if (diagEl) diagEl.value = data.diag;
    toolSetStatus("toolVanyaStatus", data.token && data.token.length < 36 ? "Token выглядит обрезанным" : "Endpoint готов", data.token ? data.token.length >= 36 : true);
    return data;
  } catch (e) {
    if (endpointEl) endpointEl.value = "";
    if (diagEl) diagEl.value = e.message;
    toolSetStatus("toolVanyaStatus", e.message, false);
    return null;
  }
}

function toolDecodeB64Loose(text) {
  try { return toolBase64ToUtf8(text); } catch (e) { return text || ""; }
}

function toolVanyaFetch() {
  const data = toolVanyaBuild();
  const responseEl = document.getElementById("toolVanyaResponse");
  if (!data || !data.endpoint) return;
  if (responseEl) responseEl.value = "";
  toolSetStatus("toolVanyaStatus", "Запрашиваю config...", true);
  const body = new URLSearchParams();
  body.set("url", data.endpoint);
  fetch("/cgi-bin/vanya-fetch", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString()
  }).then((r) => r.json()).then((json) => {
    const text = toolDecodeB64Loose(json.output_b64 || json.error_b64 || "");
    if (responseEl) responseEl.value = text;
    if (json.ok) toolSetStatus("toolVanyaStatus", `HTTP ${json.status || 200}`, true);
    else toolSetStatus("toolVanyaStatus", json.status ? `HTTP ${json.status}` : "Ошибка запроса", false);
  }).catch((e) => {
    if (responseEl) responseEl.value = e.message;
    toolSetStatus("toolVanyaStatus", "Ошибка CGI/fetch: " + e.message, false);
  });
}

function toolHappInspect() {
  const input = document.getElementById("toolHappInput")?.value || "";
  const resultEl = document.getElementById("toolHappResult");
  const info = toolHappPrefixInfo(input);
  if (!input.trim()) {
    if (resultEl) resultEl.value = "";
    toolSetStatus("toolHappStatus", "", true);
    return;
  }
  if (!info.prefix) {
    if (resultEl) resultEl.value = "";
    toolSetStatus("toolHappStatus", "Не найден happ://crypt* prefix", false);
    return;
  }
  const lines = [
    "Декодер Happ пока не подключен к native liberror-code.so.",
    "",
    `type: ${info.type}`,
    `mode: ${info.mode}`,
    `payload length: ${info.payload.length}`
  ];
  if (info.type === "CRYPTO5") {
    const preNative = toolChunkShuffle(info.payload, 6, [1, 3, 5, 0, 2, 4]);
    lines.push(`native input length: ${preNative.length}`);
  } else {
    lines.push(`native call: ErrorCodeJNIWrapper.m10523b(${info.ordinal}, payload)`);
  }
  lines.push("");
  lines.push("Для реального URL подписки нужен backend, который вызовет Android/JNI или портирует native decrypt.");
  if (resultEl) resultEl.value = lines.join("\n");
  toolSetStatus("toolHappStatus", `${info.type} найден, нужен native decrypt`, false);
}

function toolHappDecode() {
  const input = document.getElementById("toolHappInput")?.value || "";
  const resultEl = document.getElementById("toolHappResult");
  const info = toolHappPrefixInfo(input);
  if (!info.prefix) {
    if (resultEl) resultEl.value = "";
    toolSetStatus("toolHappStatus", "Не найден happ://crypt* prefix", false);
    return;
  }
  if (resultEl) resultEl.value = "";
  toolSetStatus("toolHappStatus", "Расшифровываю...", true);
  const body = new URLSearchParams();
  body.set("link", input.trim());
  fetch("/cgi-bin/noop-disabled", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString()
  }).then((r) => r.json()).then((json) => {
    const text = toolDecodeB64Loose(json.output_b64 || json.error_b64 || "");
    if (resultEl) resultEl.value = text;
    toolSetStatus("toolHappStatus", json.ok ? "Готово" : "Ошибка decrypt", !!json.ok);
  }).catch((e) => {
    if (resultEl) resultEl.value = e.message;
    toolSetStatus("toolHappStatus", "Ошибка CGI/fetch: " + e.message, false);
  });
}

function toolYamlScalar(value) {
  return JSON.stringify(String(value ?? ""));
}

function toolVanyaProxyName(cfg) {
  const tag = String(cfg?.tag || "").trim();
  return tag || [cfg?.server, cfg?.server_port || cfg?.port].filter(Boolean).join(":") || "VanyaVPN";
}

// Ключ ssconf отдаёт либо старый JSON Outline (method, password, server,
// server_port), либо новый формат динамических ключей Outline — YAML (или тот
// же объект в JSON) с transport: { $type: tcpudp, tcp: …, udp: … }, где у
// shadowsocks есть cipher, secret, endpoint и необязательный prefix.
function toolVanyaConfigToOutputs(text) {
  let cfg;
  try {
    cfg = JSON.parse(text);
  } catch (e) {
    if (!/^\s*transport\s*:/m.test(text)) throw e;
    cfg = toolParseSimpleYaml(text);
  }
  if (cfg && typeof cfg === "object" && cfg.transport) return toolVanyaOutlineToOutputs(cfg);
  const method = String(cfg.method || cfg.cipher || "").trim();
  const password = String(cfg.password || "").trim();
  const server = String(cfg.server || "").trim();
  const port = String(cfg.server_port || cfg.port || "").trim();
  if (!method || !password || !server || !port) {
    throw new Error("в JSON нет method/password/server/server_port");
  }
  const name = toolVanyaProxyName(cfg);
  const user = toolUtf8ToBase64(`${method}:${password}`).replace(/=+$/g, "");
  const ss = `ss://${user}@${toolHostPort(server, port)}#${encodeURIComponent(name)}`;
  const yaml = [
    "proxies:",
    `  - name: ${toolYamlScalar(name)}`,
    "    type: ss",
    `    server: ${toolYamlScalar(server)}`,
    `    port: ${Number(port) || toolYamlScalar(port)}`,
    `    cipher: ${toolYamlScalar(method)}`,
    `    password: ${toolYamlScalar(password)}`,
    "    udp: true"
  ].filter(Boolean).join("\n");
  return { ss, yaml, cfg, notes: [] };
}

// toolParseSimpleYaml — YAML конфига Outline: вложенные словари по отступам,
// скаляры в кавычках или без и многострочные блоки «|» (в них ключи Vanya
// кладут JSON sing-box). Списков там нет.
function toolParseSimpleYaml(text) {
  const root = {};
  const stack = [{ indent: -1, obj: root }];
  const unquote = (v) => {
    v = v.trim();
    if (v.startsWith('"')) return JSON.parse(v);
    if (v.startsWith("'")) return v.slice(1, -1).replace(/''/g, "'");
    return v.replace(/\s+#.*$/, "");
  };
  const lines = String(text).split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const raw = lines[i];
    const line = raw.trim();
    if (!line || line.startsWith("#")) continue;
    const indent = raw.length - raw.trimStart().length;
    const m = line.match(/^("[^"]*"|'[^']*'|[^:]+?)\s*:(?:\s+(.*))?$/);
    if (!m) throw new Error("YAML: не разобрана строка «" + line + "»");
    while (stack.length > 1 && indent <= stack[stack.length - 1].indent) stack.pop();
    const parent = stack[stack.length - 1].obj;
    const key = unquote(m[1]);
    const value = m[2] === undefined ? "" : m[2].trim();
    if (/^[|>][+-]?$/.test(value)) {
      // Блок: все следующие строки глубже ключа (и пустые между ними).
      const block = [];
      while (i + 1 < lines.length) {
        const next = lines[i + 1];
        if (next.trim() && next.length - next.trimStart().length <= indent) break;
        block.push(next);
        i++;
      }
      const cut = Math.min(...block.filter((l) => l.trim()).map((l) => l.length - l.trimStart().length));
      const body = block.map((l) => l.slice(Number.isFinite(cut) ? cut : 0));
      parent[key] = value[0] === ">" ? body.join(" ").trim() : body.join("\n").replace(/\n+$/, value.endsWith("-") ? "" : "\n");
    } else if (value === "") {
      const obj = {};
      parent[key] = obj;
      stack.push({ indent, obj });
    } else {
      parent[key] = unquote(value);
    }
  }
  return root;
}

// toolVanyaOutlineEndpoint — адрес shadowsocks у Outline: строка host:port,
// { $type: dial, address } или { $type: websocket, url }.
function toolVanyaOutlineEndpoint(ep) {
  if (typeof ep === "string") ep = { $type: "dial", address: ep };
  if (!ep || typeof ep !== "object") throw new Error("в конфиге нет endpoint");
  const type = String(ep.$type || "dial");
  if (type === "dial") {
    const addr = String(ep.address || "").trim();
    const m = addr.match(/^\[?([^\]]+?)\]?:(\d+)$/);
    if (!m) throw new Error("endpoint без host:port: " + addr);
    return { server: m[1], port: m[2] };
  }
  if (type === "websocket") {
    const u = new URL(String(ep.url || ""));
    const tls = u.protocol === "wss:";
    return { server: u.hostname, port: u.port || (tls ? "443" : "80"), ws: { tls, host: u.hostname, path: u.pathname + u.search } };
  }
  throw new Error("endpoint $type: " + type + " не поддерживается");
}

// toolVanyaSingbox — transport $type: singbox: в config лежит JSON sing-box.
// Узлы shadowsocks, vless, trojan и hysteria2 становятся ссылками и записями
// mihomo; тот, на который в итоге ведёт route.final, — первым.
function toolVanyaSingboxToOutputs(t) {
  const sb = typeof t.config === "string" ? JSON.parse(t.config) : t.config;
  const obs = Array.isArray(sb && sb.outbounds) ? sb.outbounds : [];
  const byTag = new Map(obs.map((o) => [o.tag, o]));
  const resolve = (tag, seen = new Set()) => {
    const o = byTag.get(tag);
    if (!o || seen.has(tag)) return null;
    seen.add(tag);
    if (Array.isArray(o.outbounds)) {
      for (const sub of [o.default, ...o.outbounds]) {
        const r = sub && resolve(sub, seen);
        if (r) return r;
      }
      return null;
    }
    return o;
  };
  const main = resolve(sb && sb.route && sb.route.final);
  const loc = String(t.location || "").trim();
  const name = (o) => (loc ? loc + " " : "") + (o.tag || o.type);
  const nodes = obs.filter((o) => ["shadowsocks", "vless", "trojan", "hysteria2"].includes(o.type));
  nodes.sort((a, b) => (b === main) - (a === main));
  if (!nodes.length) throw new Error("в config sing-box нет shadowsocks, vless, trojan или hysteria2");
  const links = [];
  const yaml = ["proxies:"];
  const notes = [];
  for (const o of nodes) {
    const out = toolSingboxNode(o, name(o));
    links.push(out.link);
    yaml.push(...out.yaml);
    notes.push(...out.notes);
  }
  if (main) notes.unshift("основной узел: " + name(main) + " (route.final)");
  return { ss: links.join("\n"), yaml: yaml.join("\n"), cfg: { tag: main ? name(main) : name(nodes[0]) }, notes };
}

// toolSingboxNode — один outbound sing-box: ссылка и запись mihomo.
function toolSingboxNode(o, name) {
  const host = String(o.server || "");
  const port = String(o.server_port || "");
  const hp = toolHostPort(host, port);
  const tls = o.tls && o.tls.enabled ? o.tls : null;
  const reality = tls && tls.reality && tls.reality.enabled ? tls.reality : null;
  const fp = tls && tls.utls && tls.utls.enabled ? (tls.utls.fingerprint || "chrome") : "";
  const tr = o.transport || {};
  const notes = [];
  const y = [`  - name: ${toolYamlScalar(name)}`];
  const q = new URLSearchParams();
  const tlsYaml = () => {
    if (!tls) return;
    if (o.type !== "trojan" && o.type !== "hysteria2") y.push("    tls: true");
    if (tls.server_name) y.push(`    ${o.type === "vless" ? "servername" : "sni"}: ${toolYamlScalar(tls.server_name)}`);
    if (tls.insecure) y.push("    skip-cert-verify: true");
    if (Array.isArray(tls.alpn) && tls.alpn.length) y.push(`    alpn: [${tls.alpn.map(toolYamlScalar).join(", ")}]`);
    if (fp) y.push(`    client-fingerprint: ${toolYamlScalar(fp)}`);
    if (reality) {
      y.push("    reality-opts:", `      public-key: ${toolYamlScalar(reality.public_key || "")}`);
      if (reality.short_id) y.push(`      short-id: ${toolYamlScalar(reality.short_id)}`);
    }
    q.set("security", reality ? "reality" : "tls");
    if (tls.server_name) q.set("sni", tls.server_name);
    if (fp) q.set("fp", fp);
    if (reality) {
      q.set("pbk", reality.public_key || "");
      if (reality.short_id) q.set("sid", reality.short_id);
    }
    if (tls.insecure) q.set("allowInsecure", "1");
    if (Array.isArray(tls.alpn) && tls.alpn.length) q.set("alpn", tls.alpn.join(","));
  };
  const transportYaml = () => {
    const type = tr.type || "tcp";
    q.set("type", type === "http" ? "h2" : type);
    if (type === "ws") {
      y.push("    network: ws", "    ws-opts:", `      path: ${toolYamlScalar(tr.path || "/")}`);
      const wsHost = tr.headers && tr.headers.Host;
      if (wsHost) y.push("      headers:", `        Host: ${toolYamlScalar(wsHost)}`);
      q.set("path", tr.path || "/");
      if (wsHost) q.set("host", wsHost);
    } else if (type === "grpc") {
      y.push("    network: grpc", "    grpc-opts:", `      grpc-service-name: ${toolYamlScalar(tr.service_name || "")}`);
      q.set("serviceName", tr.service_name || "");
    } else if (type !== "tcp") {
      notes.push(name + ": транспорт " + type + " не перенесён");
    }
  };
  if (o.type === "shadowsocks") {
    const user = toolUtf8ToBase64(`${o.method}:${o.password}`).replace(/=+$/g, "");
    const udp = o.network !== "tcp";
    y.push("    type: ss", `    server: ${toolYamlScalar(host)}`, `    port: ${Number(port)}`,
      `    cipher: ${toolYamlScalar(o.method)}`, `    password: ${toolYamlScalar(o.password)}`, `    udp: ${udp}`);
    if (o.plugin) notes.push(name + ": plugin " + o.plugin + " не перенесён");
    return { link: `ss://${user}@${hp}#${encodeURIComponent(name)}`, yaml: y, notes };
  }
  if (o.type === "vless") {
    y.push("    type: vless", `    server: ${toolYamlScalar(host)}`, `    port: ${Number(port)}`,
      `    uuid: ${toolYamlScalar(o.uuid)}`, "    udp: true");
    if (o.flow) y.push(`    flow: ${toolYamlScalar(o.flow)}`);
    q.set("encryption", "none");
    if (o.flow) q.set("flow", o.flow);
    tlsYaml();
    transportYaml();
    return { link: `vless://${encodeURIComponent(o.uuid)}@${hp}?${q}#${encodeURIComponent(name)}`, yaml: y, notes };
  }
  if (o.type === "trojan") {
    y.push("    type: trojan", `    server: ${toolYamlScalar(host)}`, `    port: ${Number(port)}`,
      `    password: ${toolYamlScalar(o.password)}`, "    udp: true");
    tlsYaml();
    transportYaml();
    return { link: `trojan://${encodeURIComponent(o.password)}@${hp}?${q}#${encodeURIComponent(name)}`, yaml: y, notes };
  }
  // hysteria2
  y.push("    type: hysteria2", `    server: ${toolYamlScalar(host)}`, `    port: ${Number(port)}`,
    `    password: ${toolYamlScalar(o.password || "")}`);
  if (o.obfs && o.obfs.type) {
    y.push(`    obfs: ${toolYamlScalar(o.obfs.type)}`, `    obfs-password: ${toolYamlScalar(o.obfs.password || "")}`);
    q.set("obfs", o.obfs.type);
    q.set("obfs-password", o.obfs.password || "");
  }
  tlsYaml();
  q.delete("security");
  q.delete("type");
  return { link: `hysteria2://${encodeURIComponent(o.password || "")}@${hp}?${q}#${encodeURIComponent(name)}`, yaml: y, notes };
}

function toolVanyaOutlineToOutputs(cfg) {
  const t = cfg.transport;
  if (t.$type === "singbox") return toolVanyaSingboxToOutputs(t);
  const tcp = t.$type === "tcpudp" ? t.tcp : t;
  const udp = t.$type === "tcpudp" ? t.udp : null;
  if (!tcp || tcp.$type !== "shadowsocks") {
    throw new Error("transport.tcp — не shadowsocks ($type: " + String(tcp && tcp.$type) + ")");
  }
  const cipher = String(tcp.cipher || "").trim();
  const secret = String(tcp.secret || "").trim();
  if (!cipher || !secret) throw new Error("в transport нет cipher/secret");
  const ep = toolVanyaOutlineEndpoint(tcp.endpoint);
  const name = ep.server || "VanyaVPN";
  const notes = [];
  if (tcp.prefix) notes.push("prefix «" + tcp.prefix + "» в mihomo не задаётся: соединение пойдёт без него");
  let udpOn = !ep.ws;
  if (udp && !ep.ws) {
    try {
      const u = toolVanyaOutlineEndpoint(udp.endpoint);
      if (u.server !== ep.server || u.port !== ep.port) {
        notes.push("UDP у Outline на " + toolHostPort(u.server, u.port) + ", а mihomo шлёт UDP на тот же адрес, что TCP");
      }
    } catch (e) { /* UDP без своего адреса — как у TCP */ }
  }
  if (ep.ws) notes.push("shadowsocks через WebSocket: в mihomo это v2ray-plugin, UDP через него не идёт");
  const user = toolUtf8ToBase64(`${cipher}:${secret}`).replace(/=+$/g, "");
  let query = "";
  const yaml = [
    "proxies:",
    `  - name: ${toolYamlScalar(name)}`,
    "    type: ss",
    `    server: ${toolYamlScalar(ep.server)}`,
    `    port: ${Number(ep.port) || toolYamlScalar(ep.port)}`,
    `    cipher: ${toolYamlScalar(cipher)}`,
    `    password: ${toolYamlScalar(secret)}`,
    `    udp: ${udpOn}`
  ];
  if (ep.ws) {
    const opts = ["v2ray-plugin", "mode=websocket"];
    if (ep.ws.tls) opts.push("tls");
    opts.push("host=" + ep.ws.host, "path=" + ep.ws.path);
    query = "?plugin=" + encodeURIComponent(opts.join(";"));
    yaml.push(
      "    plugin: v2ray-plugin",
      "    plugin-opts:",
      "      mode: websocket",
      `      tls: ${ep.ws.tls}`,
      `      host: ${toolYamlScalar(ep.ws.host)}`,
      `      path: ${toolYamlScalar(ep.ws.path)}`
    );
  }
  notes.forEach((n) => yaml.push("# " + n));
  const ss = `ss://${user}@${toolHostPort(ep.server, ep.port)}${query}#${encodeURIComponent(name)}`;
  return { ss, yaml: yaml.join("\n"), cfg: { tag: name }, notes };
}

function toolVanyaRenderConfig(text) {
  const responseEl = document.getElementById("toolVanyaResponse");
  const ssEl = document.getElementById("toolVanyaSs");
  const yamlEl = document.getElementById("toolVanyaYaml");
  if (responseEl) responseEl.value = text || "";
  if (ssEl) ssEl.value = "";
  if (yamlEl) yamlEl.value = "";
  if (!String(text || "").trim()) return null;
  const out = toolVanyaConfigToOutputs(text);
  if (ssEl) ssEl.value = out.ss;
  if (yamlEl) yamlEl.value = out.yaml;
  return out;
}

function toolVanyaBuild() {
  const input = document.getElementById("toolVanyaInput")?.value || "";
  const domain = document.getElementById("toolVanyaDomain")?.value || "";
  const endpointEl = document.getElementById("toolVanyaEndpoint");
  const diagEl = document.getElementById("toolVanyaDiag");
  const responseEl = document.getElementById("toolVanyaResponse");
  const ssEl = document.getElementById("toolVanyaSs");
  const yamlEl = document.getElementById("toolVanyaYaml");
  if (!input.trim()) {
    if (endpointEl) endpointEl.value = "";
    if (diagEl) diagEl.value = "";
    if (responseEl) responseEl.value = "";
    if (ssEl) ssEl.value = "";
    if (yamlEl) yamlEl.value = "";
    toolSetStatus("toolVanyaStatus", "", true);
    return null;
  }
  try {
    const data = toolVanyaNormalizeInput(input, domain);
    if (endpointEl) endpointEl.value = data.endpoint;
    if (diagEl) diagEl.value = [
      `token: ${data.token || "not detected"}`,
      `endpoint: ${data.endpoint}`,
      "ss:// fragment after # is proxy name",
      data.token && data.token.length < 36 ? "warning: token выглядит обрезанным" : ""
    ].filter(Boolean).join("\n");
    toolSetStatus("toolVanyaStatus", data.token && data.token.length < 36 ? "Token выглядит обрезанным" : "Endpoint готов", data.token ? data.token.length >= 36 : true);
    return data;
  } catch (e) {
    if (endpointEl) endpointEl.value = "";
    if (diagEl) diagEl.value = e.message;
    toolSetStatus("toolVanyaStatus", e.message, false);
    return null;
  }
}

function toolVanyaFetch() {
  const data = toolVanyaBuild();
  const responseEl = document.getElementById("toolVanyaResponse");
  const ssEl = document.getElementById("toolVanyaSs");
  const yamlEl = document.getElementById("toolVanyaYaml");
  if (!data || !data.endpoint) return;
  if (responseEl) responseEl.value = "";
  if (ssEl) ssEl.value = "";
  if (yamlEl) yamlEl.value = "";
  toolSetStatus("toolVanyaStatus", "Запрашиваю config...", true);
  const body = new URLSearchParams();
  body.set("url", data.endpoint);
  fetch("/cgi-bin/vanya-fetch", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString()
  }).then((r) => r.json()).then((json) => {
    const text = toolDecodeB64Loose(json.output_b64 || json.error_b64 || "");
    if (json.ok) {
      try {
        const rendered = toolVanyaRenderConfig(text);
        toolSetStatus("toolVanyaStatus", rendered ? `HTTP ${json.status || 200}, ${toolVanyaProxyName(rendered.cfg)}` : `HTTP ${json.status || 200}`, true);
      } catch (e) {
        if (responseEl) responseEl.value = text;
        toolSetStatus("toolVanyaStatus", `HTTP ${json.status || 200}, JSON не превращён в ss://: ${e.message}`, false);
      }
    } else {
      if (responseEl) responseEl.value = text;
      toolSetStatus("toolVanyaStatus", json.status ? `HTTP ${json.status}` : "Ошибка запроса", false);
    }
  }).catch((e) => {
    if (responseEl) responseEl.value = e.message;
    toolSetStatus("toolVanyaStatus", "Ошибка CGI/fetch: " + e.message, false);
  });
}

function toolHappDecode() {
  toolHappInspect();
}

function toolVanyaFetch() {
  const data = toolVanyaBuild();
  const responseEl = document.getElementById("toolVanyaResponse");
  const ssEl = document.getElementById("toolVanyaSs");
  const yamlEl = document.getElementById("toolVanyaYaml");
  if (!data || !data.endpoint) return;
  if (responseEl) responseEl.value = "";
  if (ssEl) ssEl.value = "";
  if (yamlEl) yamlEl.value = "";
  toolSetStatus("toolVanyaStatus", "Запрашиваю config...", true);
  const body = new URLSearchParams();
  body.set("url", data.endpoint);
  fetch("/cgi-bin/vanya-fetch", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString()
  }).then((r) => r.json()).then((json) => {
    const text = toolDecodeB64Loose(json.output_b64 || json.error_b64 || "");
    try {
      const rendered = toolVanyaRenderConfig(text);
      if (rendered) {
        const status = json.status && Number(json.status) > 0 ? `HTTP ${json.status}` : "config получен";
        const notes = rendered.notes && rendered.notes.length ? " — " + rendered.notes.join("; ") : "";
        toolSetStatus("toolVanyaStatus", `${status}, ${toolVanyaProxyName(rendered.cfg)}${notes}`, true);
        toolVanyaPersist();
        return;
      }
    } catch (e) {
      if (responseEl) responseEl.value = text;
      toolSetStatus("toolVanyaStatus", json.ok ? `JSON не превращён в ss://: ${e.message}` : (json.status ? `HTTP ${json.status}` : "Ошибка запроса"), false);
      toolVanyaPersist();
      return;
    }
    if (responseEl) responseEl.value = text;
    toolSetStatus("toolVanyaStatus", json.ok ? "Пустой ответ" : (json.status ? `HTTP ${json.status}` : "Ошибка запроса"), !!json.ok);
    toolVanyaPersist();
  }).catch((e) => {
    if (responseEl) responseEl.value = e.message;
    toolSetStatus("toolVanyaStatus", "Ошибка CGI/fetch: " + e.message, false);
    toolVanyaPersist();
  });
}

function toolParam(params, key, value) {
  if (value === undefined || value === null || value === "") return;
  params.set(key, String(value));
}

// Имя отпечатка Xray в имя mihomo: Xray принимает и имена uTLS
// («HelloFirefox_120»), mihomo на них пишет «wrong clientFingerprint» и идёт
// без uTLS. То же, что fpName в xray2mihomo.jq.
function toolFpName(value) {
  if (value === undefined || value === null) return "";
  const f = String(value).trim().toLowerCase();
  if (f === "hellochrome_120") return "chrome120";
  if (f === "hellofirefox_120") return "firefox120";
  if (f === "hellosafari_16_0") return "safari16";
  if (f === "hellogolang") return "";
  if (f.startsWith("hellorandomized") || f === "randomizednoalpn") return "randomized";
  const m = /^hello(chrome|firefox|safari|ios|edge|360|qq|android)_/.exec(f);
  return m ? m[1] : f;
}

function toolFirst(obj, keys) {
  for (const k of keys) {
    if (obj && obj[k] !== undefined && obj[k] !== null && obj[k] !== "") return obj[k];
  }
  return "";
}

function toolHostPort(host, port) {
  const h = String(host || "");
  return h.includes(":") && !h.startsWith("[") ? `[${h}]:${port || ""}` : `${h}:${port || ""}`;
}

function toolTag(ob, fallback) {
  return ob.tag || ob.ps || ob.remark || ob.name || fallback || "proxy";
}

function toolUriScheme(uri) {
  const m = String(uri || "").match(/^([a-z0-9+.-]+):\/\//i);
  return m ? m[1].toUpperCase() : "URI";
}

function toolParseJsonString(value) {
  if (typeof value !== "string") return value;
  const s = value.trim();
  if (!s || !"[{".includes(s[0])) return value;
  try { return JSON.parse(s); } catch (e) { return value; }
}

function toolNormalizeJson(value, depth = 0) {
  if (depth > 8) return value;
  value = toolParseJsonString(value);
  if (Array.isArray(value)) return value.map((x) => toolNormalizeJson(x, depth + 1));
  if (!value || typeof value !== "object") return value;
  const out = {};
  Object.keys(value).forEach((k) => { out[k] = toolNormalizeJson(value[k], depth + 1); });
  return out;
}

function toolLooksLikeOutbound(ob) {
  if (!ob || typeof ob !== "object" || Array.isArray(ob)) return false;
  if (ob.protocol || ob.settings || ob.streamSettings) return true;
  if (ob.vnext || ob.servers || ob.address || ob.server || ob.id || ob.password || ob.method) return true;
  return false;
}

function toolFindOutbounds(root) {
  const found = [];
  const seen = new Set();
  function add(ob, path) {
    const norm = toolNormalizeOutbound(ob);
    if (!toolLooksLikeOutbound(norm)) return;
    if (seen.has(norm)) return;
    seen.add(norm);
    found.push({ ob: norm, path });
  }
  function walk(node, path, insideOutbounds) {
    node = toolNormalizeJson(node);
    if (!node || typeof node !== "object") return;
    if (Array.isArray(node)) {
      node.forEach((item, idx) => {
        if (insideOutbounds && toolLooksLikeOutbound(toolNormalizeJson(item))) add(item, `${path}[${idx}]`);
        walk(item, `${path}[${idx}]`, false);
      });
      return;
    }
    if (insideOutbounds && toolLooksLikeOutbound(node)) add(node, path);
    Object.keys(node).forEach((key) => {
      const val = node[key];
      if (key === "outbounds") walk(val, `${path}.outbounds`, true);
      else if (key === "outbound") {
        if (toolLooksLikeOutbound(toolNormalizeJson(val))) add(val, `${path}.outbound`);
        walk(val, `${path}.outbound`, false);
      } else {
        walk(val, `${path}.${key}`, false);
      }
    });
  }
  if (Array.isArray(root)) walk(root, "$", true);
  else walk(root, "$", false);
  return found;
}

function toolInferProtocol(ob) {
  const proto = String(ob.protocol || ob.type || "").toLowerCase();
  if (proto) return proto;
  const label = String(ob.tag || ob.ps || ob.remark || ob.name || "").toLowerCase();
  if (label.includes("vless")) return "vless";
  if (label.includes("vmess")) return "vmess";
  if (label.includes("trojan")) return "trojan";
  if (label.includes("hysteria2") || label.includes("hy2")) return "hysteria2";
  if (label.includes("shadowsocks") || /\bss\b/.test(label)) return "shadowsocks";
  const s = ob.settings || ob;
  const streamSec = String((ob.streamSettings || {}).security || "").toLowerCase();
  if (s.vnext) {
    const u = s.vnext?.[0]?.users?.[0] || {};
    if (u.encryption === "none" || u.flow || streamSec === "reality") return "vless";
    return "vmess";
  }
  if (s.servers) {
    const srv = s.servers?.[0] || {};
    if (srv.method) return "shadowsocks";
    if (srv.password) return "trojan";
  }
  if (s.id && (s.encryption === "none" || s.flow || streamSec === "reality")) return "vless";
  if (s.id) return "vmess";
  if (s.method && s.password) return "shadowsocks";
  if (s.password || s.auth) return "trojan";
  return "";
}

function toolNormalizeOutbound(ob) {
  ob = toolNormalizeJson(ob || {});
  if (!ob || typeof ob !== "object") return {};
  const out = Object.assign({}, ob);
  out.settings = toolNormalizeJson(out.settings || {});
  out.streamSettings = toolNormalizeJson(out.streamSettings || out.stream || {});
  out.protocol = toolInferProtocol(out);
  return out;
}

function toolStreamParams(params, stream) {
  stream = stream || {};
  const net = stream.network || "tcp";
  const sec = stream.security || "";
  toolParam(params, "type", net);
  if (sec && sec !== "none") toolParam(params, "security", sec);
  const tls = stream.tlsSettings || {};
  const reality = stream.realitySettings || {};
  const realityInner = reality.settings || {};
  const ws = stream.wsSettings || {};
  const http = stream.httpSettings || {};
  const httpup = stream.httpupgradeSettings || {};
  const xhttp = stream.xhttpSettings || stream.splithttpSettings || {};
  const grpc = stream.grpcSettings || {};
  const kcp = stream.kcpSettings || {};
  const tcp = stream.tcpSettings || {};
  toolParam(params, "sni", tls.serverName || reality.serverName || (Array.isArray(reality.serverNames) ? reality.serverNames[0] : reality.serverNames));
  toolParam(params, "fp", toolFpName(tls.fingerprint || reality.fingerprint || realityInner.fingerprint));
  toolParam(params, "alpn", Array.isArray(tls.alpn) ? tls.alpn.join(",") : tls.alpn);
  toolParam(params, "pbk", reality.publicKey || reality.public_key || reality.password || realityInner.publicKey || realityInner.public_key || realityInner.password);
  toolParam(params, "sid", reality.shortId || reality.short_id || (Array.isArray(reality.shortIds) ? reality.shortIds[0] : reality.shortIds));
  toolParam(params, "spx", reality.spiderX);
  toolParam(params, "path", ws.path || http.path || httpup.path || xhttp.path);
  toolParam(params, "host", (ws.headers && (ws.headers.Host || ws.headers.host)) || (httpup.headers && (httpup.headers.Host || httpup.headers.host)) || (xhttp.headers && (xhttp.headers.Host || xhttp.headers.host)) || xhttp.host);
  toolParam(params, "mode", xhttp.mode);
  toolParam(params, "x_padding_bytes", xhttp.xPaddingBytes || xhttp.x_padding_bytes);
  if (xhttp && Object.keys(xhttp).some((k) => !["path", "host", "mode", "headers", "xPaddingBytes", "x_padding_bytes"].includes(k))) {
    toolParam(params, "extra", JSON.stringify(xhttp));
  }
  toolParam(params, "serviceName", grpc.serviceName);
  toolParam(params, "seed", kcp.seed);
  if (kcp.header && kcp.header.type) toolParam(params, "headerType", kcp.header.type);
  if (tcp.header && tcp.header.request && tcp.header.request.headers && tcp.header.request.headers.Host) {
    const hosts = tcp.header.request.headers.Host;
    toolParam(params, "host", Array.isArray(hosts) ? hosts.join(",") : hosts);
  }
}

function toolVnextEndpoint(settings) {
  const v = settings?.vnext?.[0] || settings || {};
  const u = v?.users?.[0] || settings?.users?.[0] || settings || {};
  return { v, u };
}

function toolBuildVless(ob, notes) {
  const { v, u } = toolVnextEndpoint(ob.settings);
  const id = u.id || ob.settings?.id;
  const host = v.address || ob.settings?.address || ob.address || ob.server;
  const port = v.port || ob.settings?.port || ob.port || 443;
  if (!host || !id) return null;
  const params = new URLSearchParams();
  toolParam(params, "encryption", u.encryption || ob.settings?.encryption || "none");
  toolParam(params, "flow", u.flow || ob.settings?.flow);
  toolStreamParams(params, ob.streamSettings);
  if (!params.has("security")) params.set("security", "none");
  return `vless://${encodeURIComponent(id)}@${toolHostPort(host, port)}?${params.toString()}#${encodeURIComponent(toolTag(ob, host))}`;
}

function toolBuildTrojan(ob) {
  const s = ob.settings?.servers?.[0] || ob.settings || {};
  const host = s.address || s.server || ob.address || ob.server;
  const port = s.port || ob.port || 443;
  const password = s.password || ob.password;
  if (!host || !password) return null;
  const params = new URLSearchParams();
  toolStreamParams(params, ob.streamSettings);
  if (!params.has("security")) params.set("security", "none");
  return `trojan://${encodeURIComponent(password)}@${toolHostPort(host, port)}?${params.toString()}#${encodeURIComponent(toolTag(ob, host))}`;
}

function toolBuildVmess(ob) {
  const { v, u } = toolVnextEndpoint(ob.settings);
  const id = u.id || ob.settings?.id;
  const host = v.address || ob.settings?.address || ob.address || ob.server;
  const port = v.port || ob.settings?.port || ob.port || 443;
  if (!host || !id) return null;
  const stream = ob.streamSettings || {};
  const ws = stream.wsSettings || {};
  const tls = stream.tlsSettings || {};
  const payload = {
    v: "2",
    ps: toolTag(ob, host),
    add: host,
    port: String(port || ""),
    id,
    aid: String(u.alterId || 0),
    scy: u.security || "auto",
    net: stream.network || "tcp",
    type: "none",
    host: (ws.headers && (ws.headers.Host || ws.headers.host)) || tls.serverName || "",
    path: ws.path || "",
    tls: stream.security === "tls" ? "tls" : "",
    sni: tls.serverName || "",
    alpn: Array.isArray(tls.alpn) ? tls.alpn.join(",") : (tls.alpn || ""),
    fp: toolFpName(tls.fingerprint)
  };
  return "vmess://" + toolUtf8ToBase64(JSON.stringify(payload));
}

function toolBuildShadowsocks(ob) {
  const s = ob.settings?.servers?.[0] || ob.settings || {};
  const host = s.address || s.server || ob.address || ob.server;
  const port = s.port || ob.port || 8388;
  const method = s.method || ob.method;
  const password = s.password || ob.password;
  if (!method || !password || !host) return null;
  const user = toolUtf8ToBase64(`${method}:${password}`).replace(/=+$/g, "");
  const params = new URLSearchParams();
  toolStreamParams(params, ob.streamSettings);
  return `ss://${user}@${toolHostPort(host, port)}${params.toString() ? "?" + params.toString() : ""}#${encodeURIComponent(toolTag(ob, host))}`;
}

function toolBuildHy2(ob) {
  const hy = ob.streamSettings?.hysteriaSettings || ob.streamSettings?.hy2Settings || {};
  const s = ob.settings?.servers?.[0] || ob.settings?.server || ob.settings || {};
  const host = s.address || s.server || ob.address || ob.server;
  const port = s.port || ob.port;
  const password = hy.auth || hy.password || s.password || s.auth || ob.settings?.password || ob.settings?.auth;
  if (!host || !password) return null;
  const params = new URLSearchParams();
  const tls = ob.streamSettings?.tlsSettings || {};
  toolParam(params, "sni", tls.serverName || s.serverName);
  toolParam(params, "alpn", Array.isArray(tls.alpn) ? tls.alpn.join(",") : tls.alpn);
  toolParam(params, "insecure", tls.allowInsecure ? "1" : "");
  toolParam(params, "obfs", hy.obfs || ob.settings?.obfs || s.obfs);
  const scheme = String(hy.version || ob.settings?.version || ob.version || "2") === "1" ? "hysteria" : "hysteria2";
  return `${scheme}://${encodeURIComponent(password)}@${toolHostPort(host, port)}?${params.toString()}#${encodeURIComponent(toolTag(ob, host))}`;
}

function toolOutboundToUri(ob, idx, notes) {
  ob = toolNormalizeOutbound(ob);
  const proto = String(ob.protocol || "").toLowerCase();
  try {
    if (proto === "vless") return toolBuildVless(ob, notes);
    if (proto === "vmess") return toolBuildVmess(ob, notes);
    if (proto === "trojan") return toolBuildTrojan(ob, notes);
    if (proto === "shadowsocks") return toolBuildShadowsocks(ob, notes);
    if (proto === "hysteria" || proto === "hysteria2" || proto === "hy2") return toolBuildHy2(ob, notes);
    notes.push(`#${idx + 1} ${toolTag(ob, "outbound")} skipped: protocol ${proto || "(empty)"}`);
    return null;
  } catch (e) {
    notes.push(`#${idx + 1} ${toolTag(ob, "outbound")} error: ${e.message}`);
    return null;
  }
}

function toolRenderXrayCards(links) {
  const wrap = document.getElementById("toolXrayCards");
  if (!wrap) return;
  if (!links.length) {
    wrap.innerHTML = '<div class="tool-link-empty">Нет сконвертированных ссылок</div>';
    return;
  }
  wrap.innerHTML = links.map((item, idx) => `
    <div class="tool-link-card">
      <div class="tool-link-meta"><b>${escapeAttr(item.name)}</b><span>${escapeAttr(item.scheme)} · #${idx + 1}</span></div>
      <code>${escapeAttr(item.uri)}</code>
      <button type="button" onclick="toolCopy('toolXrayLink${idx}', this)">Скопировать</button>
      <textarea id="toolXrayLink${idx}" class="tool-hidden-copy" readonly>${escapeAttr(item.uri)}</textarea>
    </div>
  `).join("");
}

function toolXrayConvert() {
  const input = document.getElementById("toolXrayJson")?.value || "";
  const out = document.getElementById("toolXrayLinks");
  const diag = document.getElementById("toolXrayDiag");
  const notes = [];
  toolSetStatus("toolXrayStatus", input.trim() ? "Конвертирую..." : "", true);
  if (!input.trim()) {
    if (out) out.value = "";
    if (diag) diag.value = "";
    toolRenderXrayCards([]);
    toolSetStatus("toolXrayStatus", "", true);
    return;
  }
  try {
    const json = toolNormalizeJson(JSON.parse(input));
    const outbounds = toolFindOutbounds(json);
    if (!outbounds.length) throw new Error("не найдены outbounds или похожие outbound-объекты");
    const links = [];
    outbounds.forEach((item, idx) => {
      const uri = toolOutboundToUri(item.ob || {}, idx, notes);
      if (uri) links.push({ uri, name: toolTag(item.ob || {}, `outbound-${idx + 1}`), scheme: toolUriScheme(uri) });
      else notes.push(`#${idx + 1} path: ${item.path}`);
    });
    if (out) out.value = links.map((x) => x.uri).join("\n");
    toolRenderXrayCards(links);
    if (diag) diag.value = [
      `found: ${outbounds.length}`,
      `converted: ${links.length}`,
      notes.length ? "" : "diagnostics: ok",
      ...notes
    ].filter(Boolean).join("\n");
    toolSetStatus("toolXrayStatus", `Готово: ${links.length} из ${outbounds.length}.`, true);
  } catch (e) {
    if (out) out.value = "";
    toolRenderXrayCards([]);
    if (diag) diag.value = "Ошибка JSON: " + e.message;
    toolSetStatus("toolXrayStatus", "Ошибка JSON: " + e.message, false);
  }
}

function applyTheme(theme) {
  document.documentElement.dataset.theme = theme;
  if (document.body) document.body.dataset.theme = theme;
  Store.set("mihomo-theme", theme);
  const label = document.getElementById("themeLabel");
  if (label) label.textContent = theme === "dark" ? "Светлая" : "Темная";
}

function toggleTheme() {
  const cur = document.documentElement.dataset.theme || document.body.dataset.theme;
  applyTheme(cur === "dark" ? "light" : "dark");
}

// Сколько env реально изменено относительно роутера: ровно те, по которым
// commandFor выдаст команду, — счётчик не может разойтись со списком команд.
function pendingChangeNames(scopeNames) {
  const out = [];
  for (const key of Store.keys()) {
    if (!key || !key.startsWith("mihomo-env:")) continue;
    const name = key.slice("mihomo-env:".length);
    if (!/^[A-Z0-9_]+$/.test(name)) continue;
    if (scopeNames && !scopeNames.has(name)) continue;
    const value = Store.get(key) || "";
    const original = Store.get(originalKey(name)) || "";
    if (commandFor(name, original, value, originalWasPresent(name))) out.push(name);
  }
  return out;
}

// Главная кнопка показывает, сколько правок ждёт отправки на роутер, —
// раньше это было видно только по бейджам в меню.
function updatePendingCounter() {
  const n = pendingChangeNames().length;
  document.querySelectorAll(".command-trigger").forEach((btn) => {
    let badge = btn.querySelector(".pending-count");
    if (!badge) {
      badge = document.createElement("span");
      badge.className = "pending-count";
      btn.appendChild(badge);
    }
    badge.textContent = n ? String(n) : "";
    badge.hidden = !n;
    btn.title = n ? "Изменено переменных: " + n : "Изменений нет";
  });
  // Нижняя полоса дублирует кнопку шапки, поэтому показывается, только
  // когда есть что отправлять, и тогда держится у нижнего края экрана.
  const bottom = document.querySelector(".bottom-submit");
  if (bottom) {
    const files = typeof LiveFiles !== "undefined" ? LiveFiles.changes().length : 0;
    bottom.classList.toggle("has-pending", !!(n || files));
    const label = bottom.querySelector(".bottom-submit-label");
    if (label) label.textContent = n ? "Изменений в черновике: " + n : "Файлы изменены после старта";
  }
  // Третий шаг на обзоре — «отправьте изменения»: он живой, по черновику.
  const step = document.querySelector("[data-pending-step]");
  if (step) {
    const files = typeof LiveFiles !== "undefined" ? LiveFiles.changes().length : 0;
    const any = n || files;
    step.classList.toggle("done", !any);
    const mark = step.querySelector(".step-mark");
    if (mark) mark.textContent = any ? "!" : "✓";
    step.classList.toggle("attention", !!any);
    const text = step.querySelector("[data-pending-text]");
    if (text) {
      const parts = [];
      if (n) parts.push("в черновике " + n + " изм. переменных");
      if (files) parts.push("после старта изменено файлов: " + files);
      text.textContent = any
        ? parts.join(", ").replace(/^./, (c) => c.toUpperCase()) +
          " — контейнер увидит это только после перезапуска. Сформируйте команды и вставьте их в терминал."
        : "Черновик пуст, файлы не менялись — на роутере то же, что в панели.";
    }
    const button = step.querySelector("[data-pending-button]");
    if (button) button.hidden = !any;
  }
}

function resetUiDraft() {
  // Кнопка стоит рядом с главной и стирает правки со всех страниц вместе с
  // черновиком на сервере. Один промах мышью не должен стоить часа настройки.
  const n = pendingChangeNames().length;
  if (n && typeof window.confirm === "function" &&
      !window.confirm("Сбросить все несохранённые правки на всех страницах (изменено переменных: " + n + ")? Отменить это будет нельзя.")) {
    return;
  }
  Store.keys().forEach((key) => {
    if (!key) return;
    if (key.startsWith("mihomo-env:") ||
        key.startsWith("mihomo-original:") ||
        key.startsWith("mihomo-original-present:") ||
        key.startsWith("mihomo-page:") ||
        key.startsWith("mihomo-tab:") ||
        key.startsWith("mihomo-tool:")) {
      Store.remove(key);
    }
  });
  forgetLastCommands();
  draftDeleteOnServer();
  location.reload(true);
}

function resetCurrentPageDraft() {
  const names = new Set([...document.querySelectorAll("#envForm input[name], #envForm textarea[name], #envForm select[name]")].map((el) => el.name));
  const path = location.pathname;
  const n = pendingChangeNames(names).length;
  if (n && typeof window.confirm === "function" &&
      !window.confirm("Сбросить правки на этой странице (изменено переменных: " + n + ")?")) {
    return;
  }
  Store.keys().forEach((key) => {
    if (!key) return;
    if (document.querySelector(".tools-browser") && key.startsWith("mihomo-tool:")) {
      Store.remove(key);
      return;
    }
    if (key.startsWith("mihomo-page:") && Store.get(key) === path) names.add(key.slice("mihomo-page:".length));
  });
  names.forEach((name) => {
    Store.remove(envKey(name));
    Store.remove(originalKey(name));
    Store.remove(originalPresentKey(name));
    Store.remove(pageKey(name));
  });
  forgetLastCommands();
  draftSaveDebounced();
  location.reload(true);
}

// Single source of truth for every "numbered" ENV family. The HTML still calls
// addRow(id, prefix, startAtOne) for back-compat, but addRow now ignores the
// boolean and consults this table — so SUB_LINK can have min=0 while still
// emitting numeric env names (SUB_LINK0), and LINK can keep its legacy
// "LINK == LINK0" zero-plain spelling.
// fixedId: номер — часть имени провайдера (LINK3, SUB_LINK1, BYEDPI_2…), и по
// этому имени на него ссылаются группы (…_USE) и цепочки (…_DIALER_PROXY).
// Перетаскивание и правка номера переименовывали переменную, а ссылки на неё
// оставались старыми — цепочки рвались. У таких строк номер неизменен; новая
// строка получает свободный. Там, где номер — это порядок и по имени на строку
// никто не ссылается (RULES, FAKE_IP_FILTER), перетаскивание остаётся.
const INDEXED_PREFIXES = {
  LINK:           { minIndex: 0, zeroPlain: true,  maxIndex: null, containerId: "links", fixedId: true },
  SUB_LINK:       { minIndex: 0, zeroPlain: false, maxIndex: null, containerId: "subs", fixedId: true },
  SOCKS:          { minIndex: 0, zeroPlain: false, maxIndex: 99,   containerId: "socksRows", fixedId: true },
  MIXED_IN_USER:  { minIndex: 0, zeroPlain: false, maxIndex: 99,   containerId: "mixedUsers" },
  BYEDPI_CMD:     { minIndex: 0, zeroPlain: true,  maxIndex: 99,   containerId: "byedpi", fixedId: true },
  ZAPRET_CMD:     { minIndex: 0, zeroPlain: true,  maxIndex: 99,   containerId: "zapret",  packets: "ZAPRET_PACKETS", fixedId: true },
  ZAPRET2_CMD:    { minIndex: 0, zeroPlain: true,  maxIndex: 99,   containerId: "zapret2", packets: "ZAPRET2_PACKETS", fixedId: true },
  FAKE_IP_FILTER: { minIndex: 1, zeroPlain: false, maxIndex: null, containerId: "fakeFilters" },
  RULES:          { minIndex: 1, zeroPlain: false, maxIndex: null, containerId: "rules" },
  RULE_SET:       { minIndex: 1, zeroPlain: false, maxIndex: null, containerId: "rulesets", suffix: "_BASE64" },
};

function indexedSpec(prefix) { return INDEXED_PREFIXES[prefix] || null; }

// Canonical env name (what entrypoint reads): "LINK" for LINK#0 with
// zeroPlain, "SUB_LINK0" for SUB_LINK#0 (entrypoint requires the digit).
function envNameFor(prefix, idx) {
  const spec = indexedSpec(prefix);
  const suffix = spec && spec.suffix ? spec.suffix : "";
  if (spec && spec.zeroPlain && idx === 0) return prefix + suffix;
  return prefix + idx + suffix;
}

// Human-readable label always carries the number (so "LINK" idx 0 still
// reads as "LINK0" in the UI — but the underlying `name=` stays canonical).
function displayNameFor(prefix, idx) {
  const spec = indexedSpec(prefix);
  const suffix = spec && spec.suffix ? spec.suffix : "";
  return prefix + idx + suffix;
}

// Apply display-name relabeling to a row that's already in the DOM. Walks the
// row's labels and rewrites <span> text so server-rendered rows (where idx 0
// LINK got the bare span "LINK") also pick up the "LINK0" display form.
function relabelIndexedRow(row) {
  const cfg = indexedRowConfig(row);
  if (!cfg) return;
  const idx = Number(row.dataset.index);
  if (!Number.isInteger(idx)) return;
  const envBase = envNameFor(cfg.prefix, idx);                  // "LINK" or "LINK0"
  const displayBase = displayNameFor(cfg.prefix, idx);          // always "LINK0"
  if (envBase === displayBase) return;                          // nothing to relabel
  row.querySelectorAll("label > span, .headers-editor > span").forEach((span) => {
    const txt = span.textContent;
    if (txt === envBase) span.textContent = displayBase;
    else if (txt.indexOf(envBase + "_") === 0) span.textContent = displayBase + txt.slice(envBase.length);
  });
  const titleEl = row.querySelector(".socks-title");
  if (titleEl && titleEl.textContent === envBase) titleEl.textContent = displayBase;
}

// ===== Строки провайдеров: ссылка на виду, остальное под спойлером =====
// Счётчик в заголовке спойлера показывает, сколько переменных внутри задано,
// иначе свёрнутая настройка прячет её без следа.
function updateExtrasCount(root) {
  if (!root) return;
  const list = root.matches && root.matches(".row-extras") ? [root] : [...root.querySelectorAll(".row-extras")];
  list.forEach((box) => {
    const n = [...box.querySelectorAll("input[name], select[name], textarea[name]")]
      .filter(groupFieldConfigured).length;
    const summary = box.querySelector(":scope > summary");
    if (!summary) return;
    let badge = summary.querySelector(".sec-count");
    if (!badge) {
      badge = document.createElement("span");
      badge.className = "sec-count";
      summary.appendChild(badge);
    }
    badge.textContent = n ? String(n) : "";
    badge.hidden = !n;
  });
}

// AMNEZIA_COUNTRY имеет смысл только для ссылок vpn:// Amnezia Premium —
// для остальных это лишнее поле, которое непонятно чем заполнять.
function applyLinkKind(row) {
  if (!row) return;
  const url = row.querySelector("input[data-link-url]");
  const kind = /^\s*vpn:\/\//i.test(url ? url.value : "") ? "vpn" : "other";
  row.querySelectorAll("[data-when-link]").forEach((box) => {
    const fits = box.dataset.whenLink === kind;
    const filled = boxHasValue(box);
    box.hidden = !fits && !filled;
    box.classList.toggle("dep-inactive", !fits && filled);
  });
}

function initProviderRows() {
  const form = document.getElementById("envForm");
  if (!form) return;
  document.querySelectorAll(".link-row, .sub-link-row").forEach((row) => {
    applyLinkKind(row);
    updateExtrasCount(row);
  });
  if (form.dataset.providerRowsWired === "true") return;
  form.dataset.providerRowsWired = "true";
  const refresh = (e) => {
    const row = e.target.closest ? e.target.closest(".link-row, .sub-link-row") : null;
    if (!row) return;
    applyLinkKind(row);
    updateExtrasCount(row);
  };
  form.addEventListener("input", refresh);
  form.addEventListener("change", refresh);
}

// Заголовок строки набора правил — это имя после «#» внутри env. Модальный
// редактор и ручная правка меняют значение, поэтому заголовок пересчитываем.
function updateRuleSetRowTitle(row) {
  if (!row) return;
  const input = row.querySelector('input[name^="RULE_SET"]');
  const title = row.querySelector("[data-ruleset-title]");
  if (!input || !title) return;
  let name = "";
  let size = 0;
  try {
    const decoded = ruleSetB64Decode(input.value || "");
    name = decoded.name || "";
  } catch (e) { name = ""; }
  const raw = String(input.value || "");
  size = raw.includes("#") ? raw.slice(0, raw.indexOf("#")).length : raw.length;
  // Заголовок — имя, под которым набор и группа окажутся в конфиге; если
  // entrypoint его обрежет, это видно сразу, а не после перезапуска.
  const eff = sanitizeRuleSetName(name);
  title.textContent = eff || "без имени";
  row.classList.toggle("ruleset-name-changed", !!name && eff !== name.trim());
  const small = row.querySelector(".row-title small");
  if (small) {
    small.textContent = input.name + " · " + size + " символов base64" +
      (name && eff !== name.trim() ? " · в env: «" + name.trim() + "»" + (eff ? "" : " — будет пропущен") : "");
  }
}

function initRuleSetRows() {
  const form = document.getElementById("envForm");
  if (!form) return;
  document.querySelectorAll(".ruleset-row").forEach(updateRuleSetRowTitle);
  if (form.dataset.ruleSetRowsWired === "true") return;
  form.dataset.ruleSetRowsWired = "true";
  const refresh = (e) => {
    const row = e.target.closest ? e.target.closest(".ruleset-row") : null;
    if (row) updateRuleSetRowTitle(row);
  };
  form.addEventListener("input", refresh);
  form.addEventListener("change", refresh);
}

function addRow(containerId, prefix, startAtOne) {
  const spec = indexedSpec(prefix);
  // Legacy boolean still honored only if the prefix isn't in the table.
  const minIndex = spec ? spec.minIndex : (startAtOne ? 1 : 0);
  const maxIndex = spec && Number.isInteger(spec.maxIndex) ? spec.maxIndex : null;
  const wrap = document.getElementById(containerId);
  const used = [...wrap.querySelectorAll("[data-index]")].map((x) => Number(x.dataset.index)).filter(Number.isFinite);
  let idx = minIndex;
  while (used.includes(idx)) idx++;
  if (maxIndex !== null && idx > maxIndex) return;
  let key = spec ? envNameFor(prefix, idx) : (idx === 0 && !startAtOne ? prefix : prefix + idx);
  const displayKey = spec ? displayNameFor(prefix, idx) : key;
  if (!spec && prefix === "RULE_SET") key = "RULE_SET" + idx + "_BASE64";
  const div = document.createElement("div");
  div.className = "env-row";
  if (prefix === "RULES") div.className = "env-row rule-row";
  if (prefix === "RULE_SET") div.className = "env-row rule-row ruleset-row";
  if (prefix === "BYEDPI_CMD") div.className = "env-row dpi-single-row";
  if (prefix === "ZAPRET_CMD" || prefix === "ZAPRET2_CMD") div.className = "env-row dpi-packet-row";
  if (prefix === "MIXED_IN_USER") div.className = "env-row env-row-stack mixed-user-row";
  if (prefix === "LINK") div.className = "env-row env-row-stack link-row";
  if (prefix === "SUB_LINK") div.className = "env-row env-row-stack sub-link-row";
  div.dataset.index = idx;
  div.dataset.prefix = prefix;
  div.dataset.startAtOne = (spec ? spec.minIndex >= 1 : startAtOne) ? "true" : "false";
  if (maxIndex !== null) div.dataset.maxIndex = String(maxIndex);
  // LINK и SUB_LINK рисует сервер в <template>: одна разметка на серверные и
  // добавленные здесь строки, как у панелей прокси-групп.
  const rowTplId = { LINK: "linkRowTemplate", SUB_LINK: "subLinkRowTemplate", RULE_SET: "ruleSetRowTemplate" }[prefix];
  const rowTpl = rowTplId ? document.getElementById(rowTplId) : null;
  if (rowTpl) {
    div.innerHTML = rowTpl.innerHTML.split("__NAME__").join(key).split("__DISPLAY__").join(displayKey);
  } else if (prefix === "ZAPRET_CMD" || prefix === "ZAPRET2_CMD") {
    const packets = prefix === "ZAPRET_CMD" ? "ZAPRET_PACKETS" : "ZAPRET2_PACKETS";
    const packetsKey = packets + idx;
    div.innerHTML =
      `<label><span>${displayKey}</span><input type="hidden" name="${key}" data-dpi-value data-default=""><input class="dpi-cmd" placeholder="--dpi-desync=..."></label>` +
      `<label><span>${packetsKey}</span><input name="${packetsKey}" placeholder="12"></label>` +
      `<label class="dpi-name"><span>Имя прокси</span><input class="dpi-label" placeholder="без имени"></label>` +
      `<button type="button" onclick="removeEnvRow(this)">Удалить</button>`;
  } else if (prefix === "RULES") {
    div.innerHTML = `<label><span>${displayKey}</span><input name="${key}" placeholder="DOMAIN,example.com,GLOBAL"></label><button type="button" onclick="removeEnvRow(this)">Удалить</button>`;
  } else if (prefix === "MIXED_IN_USER") {
    div.innerHTML = `<div class="mixed-user-fields"><label><span>Логин</span><input class="mixed-user-name" placeholder="username"></label><label><span>Пароль</span><input class="mixed-user-pass" type="password" placeholder="password"></label></div><input type="hidden" name="${key}" value="" data-mixed-user-value><button type="button" onclick="removeEnvRow(this)">Удалить</button>`;
  } else if (prefix === "BYEDPI_CMD") {
    div.innerHTML =
      `<label><span>${displayKey}</span><input type="hidden" name="${key}" data-dpi-value data-default=""><input class="dpi-cmd" placeholder="стратегия BYEDPI без --port и --transparent (например --tlsrec 41+s --udp-fake 1 --oob 1 --auto=torst)"></label>` +
      `<label class="dpi-name"><span>Имя прокси</span><input class="dpi-label" placeholder="без имени"></label>` +
      `<button type="button" onclick="removeEnvRow(this)">Удалить</button>`;
  } else {
    div.innerHTML = `<label><span>${displayKey}</span><input name="${key}" placeholder="значение env"></label><button type="button" onclick="removeEnvRow(this)">Удалить</button>`;
  }
  wrap.appendChild(div);
  // New row → all inputs are user drafts, never from server.
  div.querySelectorAll("input[name], textarea[name], select[name]").forEach((el) => {
    el.dataset.fromDraft = "true";
  });
  wireFieldEvents(div);
  initStrategyRow(div);
  if (prefix === "MIXED_IN_USER") initMixedUserRow(div);
  initPasswordToggles(div);
  ensureIndexedRowControls(div);
  if (prefix === "SUB_LINK" && typeof initHeadersEditors === "function") initHeadersEditors(div);
  if (typeof wirePaneValidators === "function") wirePaneValidators(div);
  applyLinkKind(div);
  updateExtrasCount(div);
  if (div.classList.contains("ruleset-row")) updateRuleSetRowTitle(div);
  sortIndexedRows(wrap);
  if (typeof refreshAllBadges === "function") refreshAllBadges();
  if (typeof renderRulesPreview === 'function') renderRulesPreview();
}

function splitMixedUserValue(value) {
  const raw = String(value || "");
  const pos = raw.indexOf("#");
  if (pos < 0) return { username: "", password: "" };
  return {
    username: raw.slice(0, pos),
    password: raw.slice(pos + 1)
  };
}

function syncMixedUserRow(row) {
  if (!row) return;
  const hidden = row.querySelector("input[data-mixed-user-value][name]");
  const username = row.querySelector(".mixed-user-name");
  const password = row.querySelector(".mixed-user-pass");
  if (!hidden || !username || !password) return;
  hidden.value = username.value && password.value ? `${username.value}#${password.value}` : "";
  rememberField(hidden);
}

// Доп. шлюзы интерфейса: <IFACE>_GATEWAY<N> = ip#имя, в UI это два поля.
function splitGatewayValue(value) {
  const raw = String(value || "");
  const pos = raw.indexOf("#");
  if (pos < 0) return { ip: raw, name: "" };
  return { ip: raw.slice(0, pos), name: raw.slice(pos + 1) };
}

function syncGatewayRow(row) {
  if (!row) return;
  const hidden = row.querySelector("input[data-gw-value][name]");
  const ip = row.querySelector(".gw-ip");
  const name = row.querySelector(".gw-name");
  if (!hidden || !ip || !name) return;
  const ipVal = ip.value.trim();
  const nameVal = name.value.trim();
  hidden.value = ipVal ? (nameVal ? `${ipVal}#${nameVal}` : ipVal) : "";
  rememberField(hidden);
}

function initGatewayRow(row) {
  if (!row || row.dataset.gwWired === "true") return;
  const hidden = row.querySelector("input[data-gw-value][name]");
  const ip = row.querySelector(".gw-ip");
  const name = row.querySelector(".gw-name");
  if (!hidden || !ip || !name) return;
  const current = splitGatewayValue(hidden.value);
  if (!ip.value && current.ip) ip.value = current.ip;
  if (!name.value && current.name) name.value = current.name;
  const onInput = () => {
    syncGatewayRow(row);
    if (typeof refreshAllBadges === "function") refreshAllBadges();
  };
  [ip, name].forEach((el) => {
    el.addEventListener("input", onInput);
    el.addEventListener("change", onInput);
  });
  row.dataset.gwWired = "true";
  syncGatewayRow(row);
}

function gatewayRowHtml(wrap, idx, value) {
  const key = `${wrap.dataset.ifaceEnv}_GATEWAY${idx}`;
  const parts = splitGatewayValue(value);
  const ph = wrap.dataset.gwPlaceholder || "10.0.0.5";
  const div = document.createElement("div");
  div.className = "env-row gw-row";
  div.dataset.index = String(idx);
  div.innerHTML =
    `<input type="hidden" name="${escapeAttr(key)}" value="${escapeAttr(value || "")}" data-gw-value>` +
    `<div class="gw-fields">` +
      `<label><span>IP шлюза</span><input class="gw-ip" value="${escapeAttr(parts.ip)}" placeholder="${escapeAttr(ph)}"></label>` +
      `<label><span>Имя выхода в mihomo</span><input class="gw-name" value="${escapeAttr(parts.name)}" placeholder="сосед-vpn"></label>` +
    `</div>` +
    `<button type="button" onclick="removeGatewayRow(this)">Удалить</button>`;
  return div;
}

function addGatewayRow(btn) {
  const block = btn.closest(".gw-block");
  const wrap = block && block.querySelector(".gw-rows");
  if (!wrap) return;
  const max = Number(wrap.dataset.maxIndex) || 99;
  const used = [...wrap.querySelectorAll(".gw-row[data-index]")].map((x) => Number(x.dataset.index)).filter(Number.isFinite);
  let idx = 1;
  while (used.includes(idx)) idx++;
  if (idx > max) return;
  const div = gatewayRowHtml(wrap, idx, "");
  wrap.appendChild(div);
  div.querySelectorAll("input[name]").forEach((el) => { el.dataset.fromDraft = "true"; });
  wireFieldEvents(div);
  initGatewayRow(div);
  const ip = div.querySelector(".gw-ip");
  if (ip) ip.focus();
  if (typeof refreshAllBadges === "function") refreshAllBadges();
}

function removeGatewayRow(btn) {
  const row = btn.closest(".gw-row");
  if (!row) return;
  const hidden = row.querySelector("input[data-gw-value][name]");
  if (hidden && hidden.name) {
    try { Store.set(envKey(hidden.name), ""); } catch (e) {}
  }
  row.remove();
  if (typeof refreshAllBadges === "function") refreshAllBadges();
}

function initGatewayRows(root) {
  const scope = root || document;
  scope.querySelectorAll(".gw-row").forEach(initGatewayRow);
  // Черновик мог добавить строки, которых ещё нет в env контейнера.
  scope.querySelectorAll(".gw-rows[data-iface-env]").forEach((wrap) => {
    const re = new RegExp(`^${wrap.dataset.ifaceEnv}_GATEWAY([0-9]+)$`);
    const have = new Set([...wrap.querySelectorAll(".gw-row[data-index]")].map((x) => Number(x.dataset.index)));
    for (const key of Store.keys()) {
      if (!key || !key.startsWith("mihomo-env:")) continue;
      const value = Store.get(key) || "";
      if (value === "") continue;
      const m = re.exec(key.slice("mihomo-env:".length));
      if (!m) continue;
      const idx = Number(m[1]);
      if (have.has(idx)) continue;
      have.add(idx);
      const div = gatewayRowHtml(wrap, idx, value);
      wrap.appendChild(div);
      // строки из черновика сервер не отдавал: original должен остаться пустым
      div.querySelectorAll("input[name]").forEach((el) => { el.dataset.fromDraft = "true"; });
      wireFieldEvents(div);
      initGatewayRow(div);
    }
    const rows = [...wrap.querySelectorAll(".gw-row[data-index]")];
    rows.sort((a, b) => Number(a.dataset.index) - Number(b.dataset.index)).forEach((r) => wrap.appendChild(r));
  });
}

function initMixedUserRow(row) {
  if (!row || row.dataset.mixedUserWired === "true") return;
  const hidden = row.querySelector("input[data-mixed-user-value][name]");
  const username = row.querySelector(".mixed-user-name");
  const password = row.querySelector(".mixed-user-pass");
  if (!hidden || !username || !password) return;
  const current = splitMixedUserValue(hidden.value);
  if (!username.value && current.username) username.value = current.username;
  if (!password.value && current.password) password.value = current.password;
  const onInput = () => {
    syncMixedUserRow(row);
    if (typeof refreshAllBadges === "function") refreshAllBadges();
  };
  username.addEventListener("input", onInput);
  username.addEventListener("change", onInput);
  password.addEventListener("input", onInput);
  password.addEventListener("change", onInput);
  row.dataset.mixedUserWired = "true";
  syncMixedUserRow(row);
}

function syncMixedUsers() {
  document.querySelectorAll(".mixed-user-row").forEach(syncMixedUserRow);
}

function initMixedUsers(root) {
  (root || document).querySelectorAll(".mixed-user-row").forEach(initMixedUserRow);
}

function initPasswordToggles(root) {
  (root || document).querySelectorAll('input[type="password"], .mixed-user-pass, .socks-password').forEach((input) => {
    if (!input || input.dataset.passwordToggle === "true") return;
    const label = input.closest("label");
    if (!label) return;
    const wrap = document.createElement("span");
    wrap.className = "password-wrap";
    input.parentNode.insertBefore(wrap, input);
    wrap.appendChild(input);
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "password-toggle";
    btn.title = "Показать пароль";
    btn.setAttribute("aria-label", "Показать пароль");
    btn.textContent = "◉";
    btn.addEventListener("click", () => {
      const show = input.type === "password";
      input.type = show ? "text" : "password";
      btn.title = show ? "Скрыть пароль" : "Показать пароль";
      btn.setAttribute("aria-label", btn.title);
      btn.textContent = show ? "◎" : "◉";
    });
    wrap.appendChild(btn);
    label.classList.add("password-field");
    input.dataset.passwordToggle = "true";
  });
}

function sortIndexedRows(wrap) {
  if (!wrap) return;
  [...wrap.children]
    .filter((row) => row.dataset && row.dataset.index !== undefined)
    .sort((a, b) => Number(a.dataset.index) - Number(b.dataset.index))
    .forEach((row) => wrap.appendChild(row));
}

function usedIndexes(wrap, skipRow) {
  return [...wrap.querySelectorAll("[data-index]")]
    .filter((row) => row !== skipRow)
    .map((x) => Number(x.dataset.index))
    .filter(Number.isInteger);
}

function nextFreeIndex(wrap, startAtOne, maxIndex) {
  const used = usedIndexes(wrap);
  let idx = startAtOne ? 1 : 0;
  while (used.includes(idx)) idx++;
  if (Number.isInteger(maxIndex) && idx > maxIndex) return null;
  return idx;
}

function escapeAttr(value) {
  return String(value || "")
    .replace(/&/g, "&amp;")
    .replace(/"/g, "&quot;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;");
}

function fakeFilterName(idx) {
  return "FAKE_IP_FILTER" + idx;
}

function baseIndexedName(prefix, idx, zeroPlain) {
  return idx === 0 && zeroPlain ? prefix : prefix + idx;
}

function indexedRowConfig(row) {
  // Prefer the explicit dataset hint set when the row was built (cheaper +
  // unambiguous). Fall back to scanning input names for legacy server-rendered
  // rows that pre-date the dataset markup.
  const datasetPrefix = row.dataset.prefix;
  if (datasetPrefix && INDEXED_PREFIXES[datasetPrefix]) {
    const spec = INDEXED_PREFIXES[datasetPrefix];
    return {
      kind: spec.suffix ? "ruleset" : (spec.packets ? "zapret" : (datasetPrefix === "LINK" || datasetPrefix === "SUB_LINK" ? "multi" : "base")),
      prefix: datasetPrefix,
      min: spec.minIndex,
      zeroPlain: !!spec.zeroPlain,
      max: Number.isInteger(spec.maxIndex) ? spec.maxIndex : null,
      packets: spec.packets,
      fixedId: !!spec.fixedId,
    };
  }
  const names = [...row.querySelectorAll("input[name], textarea[name], select[name]")].map((el) => el.name);
  // Walk INDEXED_PREFIXES longest-first to disambiguate SUB_LINK vs LINK and ZAPRET2 vs ZAPRET.
  const ordered = Object.keys(INDEXED_PREFIXES).sort((a, b) => b.length - a.length);
  for (const prefix of ordered) {
    const spec = INDEXED_PREFIXES[prefix];
    const suffix = spec.suffix ? spec.suffix.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") : "";
    // Allow either main "PREFIX(\d*)SUFFIX" or sub "PREFIX(\d*)_X" matches.
    const mainRe = new RegExp("^" + prefix + (spec.zeroPlain ? "\\d*" : "\\d+") + suffix + "$");
    const subRe = !suffix ? new RegExp("^" + prefix + (spec.zeroPlain ? "\\d*" : "\\d+") + "_[A-Z0-9_]+$") : null;
    if (names.some((name) => mainRe.test(name) || (subRe && subRe.test(name)))) {
      return {
        kind: spec.suffix ? "ruleset" : (spec.packets ? "zapret" : (prefix === "LINK" || prefix === "SUB_LINK" ? "multi" : "base")),
        prefix,
        min: spec.minIndex,
        zeroPlain: !!spec.zeroPlain,
        max: Number.isInteger(spec.maxIndex) ? spec.maxIndex : null,
        packets: spec.packets,
        fixedId: !!spec.fixedId,
      };
    }
  }
  return null;
}

function rewriteIndexedName(name, cfg, oldIdx, newIdx) {
  if (cfg.kind === "ruleset") return name.replace(new RegExp("^RULE_SET" + oldIdx + "_BASE64$"), "RULE_SET" + newIdx + "_BASE64");
  const oldBase = baseIndexedName(cfg.prefix, oldIdx, cfg.zeroPlain);
  const newBase = baseIndexedName(cfg.prefix, newIdx, cfg.zeroPlain);
  if (name === oldBase || name.indexOf(oldBase + "_") === 0) return newBase + name.slice(oldBase.length);
  if (cfg.kind === "zapret") {
    const oldPackets = baseIndexedName(cfg.packets, oldIdx, cfg.zeroPlain);
    const newPackets = baseIndexedName(cfg.packets, newIdx, cfg.zeroPlain);
    if (name === oldPackets) return newPackets;
    if (name === cfg.packets + oldIdx) return cfg.packets + newIdx;
  }
  return name;
}

function renameIndexedRow(row, nextIndex) {
  const cfg = indexedRowConfig(row);
  if (!cfg) return false;
  const oldIndex = Number(row.dataset.index);
  if (usedIndexes(row.parentElement, row).includes(nextIndex)) return false;
  // Delegate to applyIndexedBatch (single-row move) so the wasOnServer /
  // tracker-cleanup / relabel logic lives in one place.
  applyIndexedBatch(row.parentElement, [{row, to: nextIndex}]);
  return true;
}

function applyIndexedRowNumber(row, nextIndex) {
  const cfg = indexedRowConfig(row);
  if (!cfg) return false;
  const minIndex = Number.isInteger(cfg.min) ? cfg.min : 0;
  if (!Number.isInteger(nextIndex) || nextIndex < minIndex || (Number.isInteger(cfg.max) && nextIndex > cfg.max)) return false;
  return renameIndexedRow(row, nextIndex);
}

function indexedRowsIn(wrap) {
  return [...wrap.querySelectorAll(".env-row[data-index]")]
    .filter((item) => indexedRowConfig(item))
    .sort((a, b) => Number(a.dataset.index) - Number(b.dataset.index));
}

function applyIndexedBatch(wrap, moves) {
  const ops = [];
  moves.forEach(({row, to}) => {
    const cfg = indexedRowConfig(row);
    const from = Number(row.dataset.index);
    row.querySelectorAll("input[name], textarea[name], select[name]").forEach((el) => {
      const oldName = el.name;
      const newName = rewriteIndexedName(oldName, cfg, from, to);
      ops.push({row, el, oldName, newName, value: fieldValue(el), to});
    });
  });
  ops.forEach(({oldName, newName, value}) => {
    if (oldName === newName) return;
    const wasOnServer = originalWasPresent(oldName);
    if (wasOnServer) {
      // Server had oldName=V. After rename: remove V from oldName, add V at
      // newName. Keep originalKey(oldName) as the server value so commandFor
      // emits `remove`, and force originalKey(newName)="" so commandFor
      // emits `add` (rather than no-op when the value is unchanged).
      Store.set(envKey(oldName), "");
      trackRemovedEnv(oldName);
    } else {
      // Pure draft: purge old completely, no command needed.
      Store.remove(envKey(oldName));
      Store.remove(originalKey(oldName));
      Store.remove(originalPresentKey(oldName));
      Store.remove(pageKey(oldName));
    }
    // Always set originalKey(newName)="" on rename so the new row is treated
    // as an `add` against current value — keeps the "modified" badge and
    // ensures we actually emit a /container/envs/add command. Skip only if
    // the server already exposes newName (collision — leave that record
    // untouched so the rename appears as a `set`).
    if (Store.get(originalKey(newName)) === null) {
      Store.set(originalKey(newName), "");
      Store.set(originalPresentKey(newName), "0");
    }
    // Stale tracker cleanup: if newName previously had a trackRemovedEnv
    // hidden input (because it was removed by a prior op), drop it now
    // that newName is being recreated. Otherwise collectPageCommands would
    // emit a phantom `remove newName` alongside the new `add newName`.
    cleanupRemovedEnvTracker(newName);
  });
  ops.forEach(({row, el, newName, value, to}) => {
    el.name = newName;
    if (el.type === "checkbox") el.checked = value === "true";
    else el.value = value;
    const caption = el.closest("label")?.querySelector("span");
    if (caption) caption.textContent = newName;
    Store.set(envKey(newName), value);
    // pageKey is what updateNavBadges uses to attribute the change to a
    // specific side-nav link. Without it, renamed envs disappear from the
    // sidebar/tab/group count until the user reloads the page (because
    // wireFieldEvents re-sets pageKey on every server-rendered or restored
    // input). Setting it inline here keeps the badge consistent immediately.
    Store.set(pageKey(newName), location.pathname);
    row.dataset.index = to;
    const indexInput = row.querySelector(".env-index input");
    if (indexInput) indexInput.value = to;
  });
  // Stale-tracker sweep: any name currently present as a real (non-tracker)
  // form input cancels the corresponding trackRemovedEnv hidden, so a row
  // that was renamed away and then renamed back doesn't emit a stale remove.
  sweepStaleRemovedTrackers();
  sortIndexedRows(wrap);
  if (typeof renderRulesPreview === "function") renderRulesPreview();
  // After any batch rename, the relabel (display-name) and indexed-row
  // controls on the moved rows must be re-applied (the index input value
  // is updated above, but the displayed span on the LINK0 alias may have
  // diverged from the new env name).
  moves.forEach(({row}) => relabelIndexedRow(row));
  if (typeof refreshAllBadges === "function") refreshAllBadges();
  // Программный rename меняет localStorage напрямую, без input/change-events,
  // которые подняли бы draftSaveDebounced. Без явного вызова сервер не узнает.
  draftSaveDebounced();
}

function cleanupRemovedEnvTracker(name) {
  document.querySelectorAll('#envForm input[data-removed-env="' + CSS.escape(name) + '"]').forEach((el) => el.remove());
}

function sweepStaleRemovedTrackers() {
  const form = document.getElementById("envForm");
  if (!form) return;
  const realNames = new Set();
  form.querySelectorAll("input[name], textarea[name], select[name]").forEach((el) => {
    if (el.hasAttribute("data-removed-env")) return; // skip tracker inputs themselves
    if (el.name) realNames.add(el.name);
  });
  form.querySelectorAll("input[data-removed-env]").forEach((tracker) => {
    if (realNames.has(tracker.dataset.removedEnv)) tracker.remove();
  });
}

function cleanupRemovedIndexedRows() {
  document.querySelectorAll(".rows").forEach((wrap) => {
    [...wrap.querySelectorAll(".env-row[data-index]")].forEach((row) => {
      const inputs = [...row.querySelectorAll("input[name], textarea[name], select[name]")];
      // Замаскированный секрет пуст только в DOM — на сервере значение есть,
      // иначе строку LINK*/SUB_LINK* снесло бы как «удалённую пользователем».
      const allEmpty = inputs.every((el) => !isSecretHidden(el) && (Store.get(envKey(el.name)) || "") === "");
      const hasOriginal = inputs.some((el) => Store.get(originalKey(el.name)) !== null);
      if (allEmpty && hasOriginal) row.remove();
    });
  });
}

// Extract numeric idx + spec for any env name that belongs to an indexed
// prefix family — including sub-keys (LINK1_DIALER_PROXY, SUB_LINK2_INTERVAL,
// ZAPRET_PACKETS3). Returns null for non-indexed env names.
function indexFromEnvName(name) {
  // ZAPRET_PACKETS<N> / ZAPRET2_PACKETS<N> are sub-companions of ZAPRET(2)_CMD<N>
  // — treat them as the parent's row so an orphan ZAPRET_PACKETS3 restores
  // ZAPRET_CMD3's row.
  let m = name.match(/^ZAPRET2_PACKETS(\d*)$/);
  if (m) {
    const idx = m[1] === "" ? 0 : Number(m[1]);
    if (idx >= 0) return { prefix: "ZAPRET2_CMD", idx, spec: INDEXED_PREFIXES.ZAPRET2_CMD, kind: "companion", subSuffix: "" };
  }
  m = name.match(/^ZAPRET_PACKETS(\d*)$/);
  if (m) {
    const idx = m[1] === "" ? 0 : Number(m[1]);
    if (idx >= 0) return { prefix: "ZAPRET_CMD", idx, spec: INDEXED_PREFIXES.ZAPRET_CMD, kind: "companion", subSuffix: "" };
  }
  // Walk prefixes longest-first so SUB_LINK wins over LINK and ZAPRET2_CMD
  // wins over ZAPRET_CMD / ZAPRET2_PACKETS.
  const prefixes = Object.keys(INDEXED_PREFIXES).sort((a, b) => b.length - a.length);
  for (const prefix of prefixes) {
    const spec = INDEXED_PREFIXES[prefix];
    const suffix = spec.suffix || "";
    // Main env: PREFIX(\d*)?SUFFIX — zeroPlain allows empty digits.
    let m = name.match(new RegExp("^" + prefix + "(\\d*)" + (suffix ? suffix.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") : "") + "$"));
    if (m) {
      if (m[1] === "" && !spec.zeroPlain) continue;
      const idx = m[1] === "" ? 0 : Number(m[1]);
      if (idx < spec.minIndex) continue;
      return { prefix, idx, spec, kind: "main", subSuffix: "" };
    }
    // Sub env: PREFIX(\d*)_SOMETHING (only if no suffix-based prefix like RULE_SET)
    if (!suffix) {
      m = name.match(new RegExp("^" + prefix + "(\\d*)_([A-Z0-9_]+)$"));
      if (m) {
        if (m[1] === "" && !spec.zeroPlain) continue;
        const idx = m[1] === "" ? 0 : Number(m[1]);
        if (idx < spec.minIndex) continue;
        // ZAPRET_PACKETS is its own pseudo-prefix exposed via spec.packets;
        // don't double-claim ZAPRET_PACKETSn as a sub-env of ZAPRET_CMD.
        // (the packets key gets restored as part of its parent's row markup)
        if (spec.packets && (prefix + "_" + m[2]).indexOf(spec.packets) === 0) {
          // accept — it's the packets companion
        }
        return { prefix, idx, spec, kind: "sub", subSuffix: "_" + m[2] };
      }
    }
  }
  return null;
}

function restoreMissingIndexedRows() {
  // Collect every (prefix, idx) that has at least one non-empty draft in
  // localStorage but no matching row in the DOM. Includes orphaned sub-keys
  // (LINK1_DIALER_PROXY without a LINK1) so the row is rebuilt and the user
  // doesn't lose the value silently.
  const needed = new Map();  // key = prefix + "#" + idx → {prefix, idx, spec}
  for (const key of Store.keys()) {
    if (!key || !key.startsWith("mihomo-env:")) continue;
    const value = Store.get(key) || "";
    if (value === "") continue;
    const info = indexFromEnvName(key.slice("mihomo-env:".length));
    if (!info) continue;
    const tag = info.prefix + "#" + info.idx;
    if (!needed.has(tag)) needed.set(tag, info);
  }
  // Subtract whatever is already in the DOM.
  document.querySelectorAll(".env-row[data-index]").forEach((row) => {
    const cfg = indexedRowConfig(row);
    if (!cfg) return;
    needed.delete(cfg.prefix + "#" + Number(row.dataset.index));
  });

  needed.forEach((info) => {
    const { prefix, idx, spec } = info;
    // SOCKS uses its own bespoke builder — delegate, then prefill from drafts.
    if (prefix === "SOCKS" && typeof addSocksRow === "function") {
      const wrap = document.getElementById(spec.containerId);
      if (!wrap) return;
      // addSocksRow auto-picks lowest free idx; we need a specific one.
      addSocksRow();
      const row = [...wrap.querySelectorAll(".socks-row")].pop();
      if (!row) return;
      row.dataset.index = idx;
      const hidden = row.querySelector('input[type="hidden"]');
      const newName = "SOCKS" + idx;
      if (hidden) {
        hidden.name = newName;
        hidden.value = Store.get(envKey(newName)) || "";
      }
      const title = row.querySelector(".socks-title");
      if (title) title.textContent = newName;
      const indexInput = row.querySelector(".env-index input");
      if (indexInput) indexInput.value = idx;
      // Decode hidden value back into sub-fields if present.
      if (hidden && hidden.value) {
        const map = {};
        hidden.value.split("#").forEach((kv) => {
          const pos = kv.indexOf("=");
          if (pos > 0) map[kv.slice(0, pos)] = kv.slice(pos + 1);
        });
        const set = (sel, v) => { const el = row.querySelector(sel); if (el && v != null) el.value = v; };
        const chk = (sel, v) => { const el = row.querySelector(sel); if (el) el.checked = v === "true"; };
        set(".socks-server", map.server);
        set(".socks-port", map.port);
        set(".socks-username", map.username);
        set(".socks-password", map.password);
        set(".socks-fingerprint", map.fingerprint);
        set(".socks-ip-version", map["ip-version"]);
        if ("tls" in map) chk(".socks-tls", map.tls);
        if ("skip-cert-verify" in map) chk(".socks-skip-cert-verify", map["skip-cert-verify"]);
        // udp default is true; explicit "false" → unchecked
        const udp = row.querySelector(".socks-udp");
        if (udp) udp.checked = map.udp !== "false";
      }
      return;
    }

    const wrap = document.getElementById(spec.containerId);
    if (!wrap) return;
    const envName = envNameFor(prefix, idx);       // canonical env (LINK / SUB_LINK0)
    const displayName = displayNameFor(prefix, idx); // visual label (LINK0 / SUB_LINK0)
    const value = Store.get(envKey(envName)) || "";

    const div = document.createElement("div");
    div.className = "env-row";
    if (prefix === "RULES") div.className = "env-row rule-row";
    else if (prefix === "RULE_SET") div.className = "env-row rule-row ruleset-row";
    else if (prefix === "BYEDPI_CMD") div.className = "env-row dpi-single-row";
    else if (prefix === "ZAPRET_CMD" || prefix === "ZAPRET2_CMD") div.className = "env-row dpi-packet-row";
    else if (prefix === "FAKE_IP_FILTER") div.className = "env-row env-row-stack fake-filter-row";
    else if (prefix === "LINK") div.className = "env-row env-row-stack link-row";
    else if (prefix === "SUB_LINK") div.className = "env-row env-row-stack sub-link-row";
    div.dataset.index = idx;
    div.dataset.prefix = prefix;
    div.dataset.startAtOne = spec.minIndex >= 1 ? "true" : "false";
    if (Number.isInteger(spec.maxIndex)) div.dataset.maxIndex = String(spec.maxIndex);

    if (prefix === "RULE_SET") {
      const rsTpl = document.getElementById("ruleSetRowTemplate");
      if (!rsTpl) return;
      div.innerHTML = rsTpl.innerHTML.split("__NAME__").join(envName);
    } else if (prefix === "RULES") {
      div.innerHTML = `<label><span>${displayName}</span><input name="${envName}" value="${escapeAttr(value)}" placeholder="DOMAIN,example.com,GLOBAL"></label><button type="button" onclick="removeEnvRow(this)">Удалить</button>`;
    } else if (prefix === "FAKE_IP_FILTER") {
      div.innerHTML = `<label><span>${displayName}</span><input name="${envName}" value="${escapeAttr(value)}" placeholder="DOMAIN,www.youtube.com,real-ip"></label><button type="button" onclick="removeEnvRow(this)">Удалить</button>`;
    } else if (prefix === "LINK" || prefix === "SUB_LINK") {
      // Та же разметка, что у серверных строк; значения черновика подставит
      // wireFieldEvents ниже — поэтому шаблон вставляется пустым.
      const rowTpl = document.getElementById(prefix === "LINK" ? "linkRowTemplate" : "subLinkRowTemplate");
      if (!rowTpl) return;
      div.innerHTML = rowTpl.innerHTML.split("__NAME__").join(envName).split("__DISPLAY__").join(displayName);
    } else if (prefix === "ZAPRET_CMD" || prefix === "ZAPRET2_CMD") {
      const packets = spec.packets;
      const packetsName = packets + idx; // ZAPRET_PACKETS / ZAPRET2_PACKETS have no zeroPlain
      const packetsVal = Store.get(envKey(packetsName)) || "";
      div.innerHTML =
        `<label><span>${displayName}</span><input type="hidden" name="${envName}" value="${escapeAttr(value)}" data-dpi-value data-default=""><input class="dpi-cmd" placeholder="--dpi-desync=..."></label>` +
        `<label><span>${packetsName}</span><input name="${packetsName}" value="${escapeAttr(packetsVal)}" placeholder="12"></label>` +
        `<label class="dpi-name"><span>Имя прокси</span><input class="dpi-label" placeholder="без имени"></label>` +
        `<button type="button" onclick="removeEnvRow(this)">Удалить</button>`;
    } else if (prefix === "BYEDPI_CMD") {
      div.innerHTML =
        `<label><span>${displayName}</span><input type="hidden" name="${envName}" value="${escapeAttr(value)}" data-dpi-value data-default=""><input class="dpi-cmd" placeholder="стратегия BYEDPI без --port и --transparent"></label>` +
        `<label class="dpi-name"><span>Имя прокси</span><input class="dpi-label" placeholder="без имени"></label>` +
        `<button type="button" onclick="removeEnvRow(this)">Удалить</button>`;
    } else {
      div.innerHTML = `<label><span>${displayName}</span><input name="${envName}" value="${escapeAttr(value)}" placeholder="значение env"></label><button type="button" onclick="removeEnvRow(this)">Удалить</button>`;
    }
    wrap.appendChild(div);
    // Mark all inputs so wireFieldEvents knows these came from a draft, not
    // from the server. Without this, wireFieldEvents would overwrite
    // originalKey with the draft value, and any subsequent Delete would
    // emit a spurious `remove` command for an env that never existed.
    div.querySelectorAll("input[name], textarea[name], select[name]").forEach((el) => {
      el.dataset.fromDraft = "true";
    });
    wireFieldEvents(div);
    initStrategyRow(div);
    ensureIndexedRowControls(div);
    if (prefix === "SUB_LINK" && typeof initHeadersEditors === "function") initHeadersEditors(div);
    if (typeof wirePaneValidators === "function") wirePaneValidators(div);
  });
  // Restored rows are appended in localStorage iteration order. Re-sort every
  // wrap we touched so #0 isn't visually orphaned at the bottom.
  document.querySelectorAll(".rows").forEach((wrap) => sortIndexedRows(wrap));
}

function shiftIndexedRow(row, targetIndex) {
  // Minimal-displacement rename used by the manual number input.
  // Rule of thumb: if the target slot is free, just rename — touch nothing
  // else. If it's occupied, locate the nearest empty slot between source
  // and target and only shift the rows in the narrow [gap..target] interval
  // to fill it. So with 1,2,4,5 and a fresh row at 0, moving 0→5 leaves
  // 1 and 2 untouched, slides 4→3 and 5→4, and the moved row lands at 5.
  const cfg = indexedRowConfig(row);
  if (!cfg) return false;
  const current = Number(row.dataset.index);
  const minIndex = Number.isInteger(cfg.min) ? cfg.min : 0;
  if (!Number.isInteger(targetIndex) || targetIndex < minIndex || (Number.isInteger(cfg.max) && targetIndex > cfg.max)) return false;
  if (targetIndex === current) return true;
  const wrap = row.parentElement;
  const rows = indexedRowsIn(wrap);
  const occupied = new Set(rows.filter((r) => r !== row).map((r) => Number(r.dataset.index)));
  const moves = [{row, to: targetIndex}];
  if (occupied.has(targetIndex)) {
    if (targetIndex > current) {
      // Walk back from (target-1) toward current looking for an empty slot.
      // If found at `gap`, only rows in (gap..target] need to shift down by 1.
      let gap = current;
      for (let i = targetIndex - 1; i > current; i--) {
        if (!occupied.has(i)) { gap = i; break; }
      }
      rows.forEach((item) => {
        const idx = Number(item.dataset.index);
        if (item !== row && idx > gap && idx <= targetIndex) moves.push({row: item, to: idx - 1});
      });
    } else {
      let gap = current;
      for (let i = targetIndex + 1; i < current; i++) {
        if (!occupied.has(i)) { gap = i; break; }
      }
      rows.forEach((item) => {
        const idx = Number(item.dataset.index);
        if (item !== row && idx >= targetIndex && idx < gap) moves.push({row: item, to: idx + 1});
      });
    }
  }
  applyIndexedBatch(wrap, moves);
  return true;
}

function moveIndexedRow(row, direction) {
  const cfg = indexedRowConfig(row);
  if (!cfg) return;
  const current = Number(row.dataset.index);
  const minIndex = Number.isInteger(cfg.min) ? cfg.min : 0;
  const target = current + direction;
  if (target < minIndex || (Number.isInteger(cfg.max) && target > cfg.max)) return;
  const other = indexedRowsIn(row.parentElement).find((item) => item !== row && Number(item.dataset.index) === target);
  const moves = [{row, to: target}];
  if (other) moves.push({row: other, to: current});
  applyIndexedBatch(row.parentElement, moves);
}

function ensureIndexedRowControls(row) {
  const cfg = indexedRowConfig(row);
  if (!cfg) return;
  row.classList.add("indexed-row");
  let grip = row.querySelector(":scope > .env-grip");
  if (!grip) {
    grip = document.createElement("div");
    grip.className = "env-grip";
    row.insertBefore(grip, row.firstElementChild);
  }
  // Колонку под ручкой оставляем и у неизменяемых строк — иначе сетка строки
  // съедет на одну колонку.
  grip.draggable = !cfg.fixedId;
  grip.textContent = cfg.fixedId ? "" : "⋮⋮";
  grip.title = cfg.fixedId ? "" : "Перетащить";
  grip.classList.toggle("env-grip-fixed", !!cfg.fixedId);
  const existing = row.querySelector(".env-index");
  if (existing && existing.querySelector("input")) {
    lockFixedIndex(row, cfg);
    wireIndexedRow(row);
    return;
  }
  if (existing) existing.remove();
  const current = Number(row.dataset.index);
  const label = document.createElement("label");
  label.className = "env-index";
  label.innerHTML = `<input type="number" step="1" value="${current}" min="${cfg.min}" aria-label="ENV number">`;
  if (Number.isInteger(cfg.max)) label.querySelector("input").max = cfg.max;
  row.insertBefore(label, grip.nextSibling);
  lockFixedIndex(row, cfg);
  wireIndexedRow(row);
}

function lockFixedIndex(row, cfg) {
  if (!cfg || !cfg.fixedId) return;
  const input = row.querySelector(".env-index input");
  if (!input) return;
  input.readOnly = true;
  input.tabIndex = -1;
  input.closest(".env-index").classList.add("env-index-fixed");
  input.title = "Номер — часть имени провайдера, и группы ссылаются на него по этому имени. " +
    "Поэтому он не меняется: новая строка сама получает свободный номер.";
}

function wireIndexedRow(row) {
  const input = row.querySelector(".env-index input");
  if (!input || input.dataset.wired === "true") return;
  input.dataset.wired = "true";
  const cfg = indexedRowConfig(row);
  const minIndex = cfg && Number.isInteger(cfg.min) ? cfg.min : 0;
  input.min = minIndex;
  if (cfg && Number.isInteger(cfg.max)) input.max = cfg.max;
  input.addEventListener("change", () => {
    if (cfg && cfg.fixedId) {
      input.value = row.dataset.index;
      return;
    }
    const nextIndex = Number(input.value);
    const overMax = cfg && Number.isInteger(cfg.max) && nextIndex > cfg.max;
    if (!Number.isInteger(nextIndex) || nextIndex < minIndex || overMax || !shiftIndexedRow(row, nextIndex)) {
      input.value = row.dataset.index;
      input.setCustomValidity("Номер вне допустимого диапазона");
      input.reportValidity();
      setTimeout(() => input.setCustomValidity(""), 1200);
    }
    if (typeof renderRulesPreview === "function") renderRulesPreview();
  });
}

function initDragAndDropForAll() {
  document.querySelectorAll(".rows").forEach((wrap) => initDragAndDrop(wrap));
}

function initDragAndDrop(wrap) {
  if (!wrap || wrap.dataset.dragWired === "true") return;
  wrap.dataset.dragWired = "true";
  let draggedRow = null;

  wrap.addEventListener("dragstart", (e) => {
    const grip = e.target.closest(".env-grip");
    const row = e.target.closest(".env-row[data-index]");
    const rowCfg = row && indexedRowConfig(row);
    if (!grip || !row || !rowCfg || rowCfg.fixedId) {
      e.preventDefault();
      return;
    }
    draggedRow = row;
    row.classList.add("dragging");
    e.dataTransfer.effectAllowed = "move";
    try { e.dataTransfer.setData("text/plain", row.dataset.index); } catch (_) {}
  });

  wrap.addEventListener("dragend", (e) => {
    const row = e.target.closest(".env-row[data-index]");
    if (row) row.classList.remove("dragging");
    draggedRow = null;
    dropIndicatorClear(wrap);
  });

  wrap.addEventListener("dragover", (e) => {
    e.preventDefault();
    if (!draggedRow) return;
    const target = computeDropTarget(wrap, e.clientY);
    dropIndicatorClear(wrap);
    if (target && target.row !== draggedRow) {
      target.row.classList.add(target.after ? "drop-target-bottom" : "drop-target-top");
    }
    const scrollZone = 60;
    const scrollSpeed = 16;
    if (e.clientY < scrollZone) {
      window.scrollBy(0, -scrollSpeed);
    } else if (e.clientY > window.innerHeight - scrollZone) {
      window.scrollBy(0, scrollSpeed);
    }
  });

  wrap.addEventListener("drop", (e) => {
    e.preventDefault();
    if (!draggedRow) return;
    const target = computeDropTarget(wrap, e.clientY);
    dropIndicatorClear(wrap);
    if (!target || target.row === draggedRow) return;
    reorderIndexedRowsByVisualOrder(draggedRow, target.row, target.after);
  });
}

function computeDropTarget(wrap, clientY) {
  const rows = [...wrap.querySelectorAll(".env-row[data-index]")].filter((r) => indexedRowConfig(r) && !r.classList.contains("dragging"));
  let closest = null;
  let minDist = Infinity;
  for (const row of rows) {
    const rect = row.getBoundingClientRect();
    const center = rect.top + rect.height / 2;
    const dist = Math.abs(clientY - center);
    if (dist < minDist) {
      minDist = dist;
      closest = {row, after: clientY > center};
    }
  }
  return closest;
}

function dropIndicatorClear(wrap) {
  wrap.querySelectorAll(".env-row[data-index]").forEach((r) => {
    r.classList.remove("drop-target-top", "drop-target-bottom");
  });
}

function reorderIndexedRowsByVisualOrder(draggedRow, targetRow, after) {
  // Drag-drop is now a thin wrapper over shiftIndexedRow — derive the desired
  // numeric target from the row at the drop position and let the minimal-
  // displacement algorithm decide what (if anything) to shift. Previously
  // we collapsed every row to a sequential cfg.min..cfg.min+N range, which
  // gratuitously renumbered untouched rows and yanked LINK15 down to LINK8
  // just because the user dragged it above LINK10.
  const cfg = indexedRowConfig(draggedRow);
  if (!cfg) return;
  const currentIdx = Number(draggedRow.dataset.index);
  const targetIdx = Number(targetRow.dataset.index);
  if (!Number.isInteger(currentIdx) || !Number.isInteger(targetIdx)) return;
  // Visually "above" → take the target's slot. "Below" → next slot after target.
  let desired = after ? targetIdx + 1 : targetIdx;
  // Skip no-op: drop is on dragged row itself or right after it where it already sits.
  if (desired === currentIdx) return;
  const minIndex = Number.isInteger(cfg.min) ? cfg.min : 0;
  if (desired < minIndex) desired = minIndex;
  if (Number.isInteger(cfg.max) && desired > cfg.max) desired = cfg.max;
  shiftIndexedRow(draggedRow, desired);
}

function ruleSetB64Decode(value) {
  const text = String(value || "");
  const hash = text.indexOf("#");
  const name = hash >= 0 ? text.slice(hash + 1) : "";
  const b64 = hash >= 0 ? text.slice(0, hash) : text;
  try {
    const plain = decodeURIComponent(escape(atob(b64)));
    return {plain, name};
  } catch (e) {
    return {plain: "", name: name || ""};
  }
}

function ruleSetB64Encode(plain, name) {
  if (!plain) return "";
  return btoa(unescape(encodeURIComponent(plain))) + (name ? "#" + name : "");
}

let ruleSetModalTarget = null;

function openRuleSetModal(btn) {
  const row = btn.closest(".env-row");
  if (!row) return;
  const input = row.querySelector('input[name^="RULE_SET"]');
  if (!input) return;
  ruleSetModalTarget = input;
  const decoded = ruleSetB64Decode(input.value);
  const nameEl = document.getElementById("ruleSetModalName");
  const plainEl = document.getElementById("ruleSetModalPlain");
  const previewEl = document.getElementById("ruleSetModalPreview");
  if (nameEl) nameEl.value = decoded.name;
  if (plainEl) plainEl.value = decoded.plain;
  if (previewEl) previewEl.textContent = input.value;
  if (plainEl) {
    const sync = () => {
      const v = ruleSetB64Encode(plainEl.value, nameEl ? nameEl.value : "");
      if (previewEl) previewEl.textContent = v;
    };
    plainEl.oninput = sync;
    if (nameEl) nameEl.oninput = sync;
    sync();
  }
  document.getElementById("ruleSetModal").hidden = false;
}

function closeRuleSetModal() {
  document.getElementById("ruleSetModal").hidden = true;
  ruleSetModalTarget = null;
}

function saveRuleSetModal() {
  if (!ruleSetModalTarget) return;
  const nameEl = document.getElementById("ruleSetModalName");
  const plainEl = document.getElementById("ruleSetModalPlain");
  const value = ruleSetB64Encode(plainEl.value, nameEl ? nameEl.value : "");
  ruleSetModalTarget.value = value;
  rememberField(ruleSetModalTarget);
  // Программная правка не порождает input-событие, а на нём висят заголовок
  // строки, бейджи и предпросмотр правил.
  ruleSetModalTarget.dispatchEvent(new Event("input", { bubbles: true }));
  ruleSetModalTarget.dispatchEvent(new Event("change", { bubbles: true }));
  closeRuleSetModal();
}

let fileEditTarget = null;
let fileEditName = "";

function addRuleSetFileRow(name, size) {
  const wrap = document.querySelector(".mount-links");
  if (!wrap) return;
  const div = document.createElement("div");
  div.className = "mount-link rule-set-file";
  div.dataset.file = name;
  const displayName = name.replace(/\.txt$/, '');
  div.innerHTML = `<span>${escapeAttr(displayName)}</span><small>${size} bytes</small><div class="file-actions"><button type="button" onclick="editRuleSetFile(this)" title="Редактировать">&#9998;</button><button type="button" onclick="deleteRuleSetFile(this)" title="Удалить">&#10005;</button></div>`;
  wrap.appendChild(div);
}

function editRuleSetFile(btn) {
  const row = btn.closest(".rule-set-file");
  if (!row) return;
  fileEditName = row.dataset.file;
  const displayName = fileEditName.replace(/\.txt$/, '');
  const titleEl = document.getElementById("fileEditTitle");
  if (titleEl) titleEl.textContent = displayName;
  const nameEl = document.getElementById("fileEditName");
  if (nameEl) { nameEl.value = displayName; nameEl.readOnly = true; }
  fetch('/cgi-bin/read-file?file=' + encodeURIComponent(fileEditName) + '&type=ruleset')
    .then((r) => { if (!r.ok) throw new Error(r.statusText); return r.text(); })
    .then((text) => {
      const plainEl = document.getElementById("fileEditPlain");
      if (plainEl) plainEl.value = text;
      document.getElementById("fileEditModal").hidden = false;
    })
    .catch((e) => alert('Не удалось прочитать файл: ' + e.message));
}

function createRuleSetFile() {
  fileEditName = "";
  const titleEl = document.getElementById("fileEditTitle");
  if (titleEl) titleEl.textContent = "Новый файл";
  const nameEl = document.getElementById("fileEditName");
  if (nameEl) { nameEl.value = ""; nameEl.readOnly = false; nameEl.focus(); }
  const hint = document.getElementById("fileEditNameHint");
  if (hint) hint.textContent = "";
  const plainEl = document.getElementById("fileEditPlain");
  if (plainEl) plainEl.value = "";
  document.getElementById("fileEditModal").hidden = false;
}

function closeFileEditModal() {
  document.getElementById("fileEditModal").hidden = true;
  fileEditName = "";
}

function saveFileEditModal() {
  const nameEl = document.getElementById("fileEditName");
  const plainEl = document.getElementById("fileEditPlain");
  if (!plainEl || !nameEl) return;
  const name = nameEl.value.trim();
  if (!name) { alert("Укажите имя файла"); return; }
  const fileName = name.endsWith(".txt") ? name : name + ".txt";
  const isNew = !nameEl.readOnly;
  if (isNew && !effectiveRuleSetName(fileName, true)) {
    alert(ruleSetNameProblem(fileName, true));
    return;
  }
  const b64 = btoa(unescape(encodeURIComponent(plainEl.value)));
  fetch('/cgi-bin/save-file', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: 'file=' + encodeURIComponent(fileName) + '&b64=' + encodeURIComponent(b64) + '&type=ruleset'
  })
    .then((r) => r.text())
    .then((text) => {
      if (text.trim() === "OK") {
        closeFileEditModal();
      } else {
        alert('Ошибка сохранения: ' + text);
      }
    })
    .catch((e) => alert('Ошибка сети: ' + e))
    .finally(() => resyncFileView("ruleset"));
}

// delete-file принимает только POST (GET удалялся бы обычной <img src>
// со стороннего сайта). Возвращает Response, чтобы вызывающие цепочки
// .then(r => r.text()) остались как были.
function deleteFileRequest(name, type) {
  const body = new URLSearchParams();
  body.set("file", name);
  body.set("type", type);
  return fetch("/cgi-bin/delete-file", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString()
  });
}

function deleteRuleSetFile(btn) {
  const row = btn.closest(".rule-set-file");
  if (!row) return;
  const name = row.dataset.file;
  if (!window.confirm("Удалить файл " + displayFileName(name.replace(/\.txt$/, '')) + "?")) return;
  row.remove();
  deleteFileRequest(name, 'ruleset')
    .then((r) => r.text())
    .then((text) => {
      if (text.trim() !== "OK") {
        alert('Ошибка удаления: ' + text);
      }
    })
    .catch((e) => alert('Ошибка сети: ' + e))
    .finally(() => resyncFileView("ruleset"));
}

let proxyEditName = "";

function yamlAnchorForFile(name) {
  return name.replace(/\.(conf|ovpn|toml)$/i, '.yaml');
}

function addProxyFileRow(name, size) {
  const wrap = document.getElementById("proxy-mount-links");
  if (!wrap) return;
  const empty = wrap.querySelector(".empty");
  if (empty) empty.remove();
  const div = document.createElement("div");
  div.className = "mount-link proxy-file";
  div.dataset.file = name;
  const anchor = yamlAnchorForFile(name);
  div.dataset.anchor = anchor;
  const displayName = name.replace(/\.(yaml|yml|conf)$/, '');
  div.innerHTML = `<a class="mount-link-title" href="yaml.html#${encodeURIComponent(anchor)}"><span>${escapeAttr(displayName)}</span><small>${size} bytes</small></a><div class="file-actions"><button type="button" onclick="editProxyFile(this)" title="Редактировать">&#9998;</button><button type="button" onclick="deleteProxyFile(this)" title="Удалить">&#10005;</button></div>`;
  wrap.appendChild(div);
}

// ===== Файлы на диске против того, что видел контейнер при старте =====
// Модель такая же, как у env, но с другой истиной:
//  • env — это то, что контейнер прочитал при запуске; всё, что правится в
//    панели, остаётся черновиком до вставки команд и перезапуска;
//  • файлы на диске меняются сразу, поэтому панель обязана показывать диск,
//    а не снимок. Но ядро, zapret и nfqws читают их тоже только при запуске —
//    значит, новый, изменённый или удалённый файл тоже ждёт перезапуска.
// Страницы рендерятся один раз при старте (render_static.sh), поэтому всё,
// что сервер напечатал из файлов, — это слепок. Живой список берётся из
// /cgi-bin/list-files, а отличие от слепка показывается как «после перезапуска».

const FILE_TYPE_LABEL = {
  ruleset: "наборы правил",
  awg: "AWG-конфиги",
  proxy: "proxies_mount",
  trusttunnel: "TrustTunnel",
  openvpn: "OpenVPN",
  fakebin: "/zapret-fakebin",
  zlist: "/zapret-lists",
};

const LiveFiles = {
  startup: undefined,
  current: {},

  // Слепок на момент рендера: {тип: {файл: cksum} | null}. null — каталог не
  // был смонтирован, сравнивать не с чем.
  readStartup() {
    if (this.startup !== undefined) return this.startup;
    const el = document.getElementById("startup-files");
    try { this.startup = el ? JSON.parse(el.textContent || "{}") : null; }
    catch (e) { this.startup = null; }
    return this.startup;
  },

  mounted(type) {
    const s = this.readStartup();
    return !!(s && s[type]);
  },

  remember(type, files) {
    this.current[type] = files || [];
    document.dispatchEvent(new CustomEvent("live-files", { detail: { type } }));
  },

  load(type) {
    return fetchFileList(type);
  },

  loadAll() {
    const types = Object.keys(FILE_TYPE_LABEL).filter((t) => this.mounted(t));
    return Promise.all(types.map((t) => this.load(t).catch(() => null)));
  },

  // new — появился после старта; changed — содержимое другое; same — тот же.
  status(type, file, sum) {
    const s = this.readStartup();
    const before = s && s[type];
    if (!before) return "unknown";
    if (!Object.prototype.hasOwnProperty.call(before, file)) return "new";
    return String(before[file]) === String(sum) ? "same" : "changed";
  },

  removed(type) {
    const s = this.readStartup();
    const before = s && s[type];
    const now = this.current[type];
    if (!before || !now) return [];
    const names = new Set(now.map((f) => f.file));
    return Object.keys(before).filter((f) => !names.has(f));
  },

  // Все отличия диска от слепка — для экрана команд и обзора.
  changes() {
    const out = [];
    Object.keys(this.current).forEach((type) => {
      (this.current[type] || []).forEach((f) => {
        const st = this.status(type, f.file, f.sum);
        if (st === "new" || st === "changed") out.push({ type, file: f.file, kind: st });
      });
      this.removed(type).forEach((file) => out.push({ type, file, kind: "removed" }));
    });
    return out;
  },

  names(type) {
    return (this.current[type] || []).map((f) => f.file);
  },
};

const FILE_STATUS_TEXT = {
  new: "новый · подключится после перезапуска",
  changed: "изменён · вступит в силу после перезапуска",
};

// Метка у строки файла: какие изменения ещё не у контейнера.
function markFileRows(container, type) {
  if (!container) return;
  const byName = new Map((LiveFiles.current[type] || []).map((f) => [f.file, f]));
  container.querySelectorAll("[data-file]").forEach((row) => {
    const f = byName.get(row.dataset.file);
    const st = f ? LiveFiles.status(type, f.file, f.sum) : "unknown";
    row.dataset.fileStatus = st;
    // Наборы, которые entrypoint пропустит: пустой файл или имя без латиницы.
    let skip = "";
    if (type === "ruleset" && f) {
      if (!effectiveRuleSetName(f.file, true)) skip = "будет пропущен: в имени нет латиницы или цифр";
      else if (!f.size) skip = "будет пропущен: файл пустой";
    }
    let warn = row.querySelector(".file-skip");
    if (skip) {
      if (!warn) {
        warn = document.createElement("span");
        warn.className = "file-status file-skip";
        (row.querySelector(".mount-link-title") || row).appendChild(warn);
      }
      warn.textContent = skip;
    } else if (warn) {
      warn.remove();
    }
    let badge = row.querySelector(".file-status:not(.file-skip)");
    if (FILE_STATUS_TEXT[st]) {
      if (!badge) {
        badge = document.createElement("span");
        badge.className = "file-status";
        const title = row.querySelector(".mount-link-title") || row;
        title.appendChild(badge);
      }
      badge.textContent = FILE_STATUS_TEXT[st];
      badge.dataset.status = st;
    } else if (badge) {
      badge.remove();
    }
  });
  renderRemovedFiles(container, type);
}

// Удалённые после старта файлы: на диске их уже нет, но запущенный контейнер
// ими пользуется до перезапуска — об этом стоит сказать, а не молчать.
function renderRemovedFiles(container, type) {
  const removed = LiveFiles.removed(type);
  let note = container.previousElementSibling;
  if (!note || !note.classList || !note.classList.contains("files-removed")) note = null;
  if (!removed.length) {
    if (note) note.remove();
    return;
  }
  if (!note) {
    note = document.createElement("div");
    note.className = "notice notice-warn files-removed";
    container.parentNode.insertBefore(note, container);
  }
  note.innerHTML = "<b>Удалены после старта контейнера</b><span>" +
    removed.map((f) => "<code>" + escapeAttr(f) + "</code>").join(", ") +
    " — запущенный контейнер ещё пользуется ими; после перезапуска их не станет.</span>";
}

// Перестроить список файлов по диску: строки рисует тот же конструктор, что
// раньше рисовал новую строку после сохранения.
function syncFileList(type, container, addRow) {
  if (!container || !LiveFiles.mounted(type)) return Promise.resolve();
  return LiveFiles.load(type).then((files) => {
    container.querySelectorAll("[data-file], .empty").forEach((el) => el.remove());
    files.forEach((f) => addRow(f.file, f.size));
    if (!files.length) {
      const empty = document.createElement("div");
      empty.className = "empty";
      empty.textContent = "Файлов нет.";
      container.appendChild(empty);
    }
    markFileRows(container, type);
  });
}

// После любой операции с файлом список перечитывается с диска: при ошибке
// удаления строка, убранная заранее, вернётся, а у изменённого файла
// появится метка «после перезапуска».
function resyncFileView(type) {
  const views = {
    ruleset: [() => document.querySelector(".mount-links.rule-set-grid"), addRuleSetFileRow],
    fakebin: [() => document.getElementById("fakebin-list"), addFakebinRow],
    zlist: [() => document.getElementById("zlist-list"), addZlistRow],
  };
  const v = views[type];
  if (!v) return LiveFiles.load(type).catch(() => {});
  return syncFileList(type, v[0](), v[1]).catch(() => {});
}

// ─── Имена наборов правил ───
// Entrypoint оставляет в имени только [A-Za-z0-9_-]: «мой_набор» превратится
// в «_», а имя из одной кириллицы — в пустое, и такой набор молча пропустят.
// У файла entrypoint сначала отрезает расширение (${raw_name%.*}), у имени
// из RULE_SET*_BASE64 — нет; дальше в обоих случаях sed 's/[^a-zA-Z0-9_-]//g'.
function sanitizeRuleSetName(raw) {
  return String(raw || "").trim().replace(/[^A-Za-z0-9_-]/g, "");
}

function effectiveRuleSetName(raw, isFile) {
  const s = String(raw || "").trim();
  return sanitizeRuleSetName(isFile === false ? s : s.replace(/\.[^.]*$/, ""));
}

function ruleSetNameProblem(raw, isFile) {
  const s = String(raw || "").trim();
  const clean = isFile === false ? s : s.replace(/\.[^.]*$/, "");
  const eff = effectiveRuleSetName(raw, isFile);
  if (!clean) return "";
  if (!eff) return "В имени нет ни одной латинской буквы или цифры — entrypoint пропустит такой набор целиком. Назовите его латиницей, например shop.";
  if (eff !== clean) return "В конфиге набор и его группа будут называться «" + eff + "»: кириллица, пробелы и прочие символы из имени вырезаются.";
  return "";
}

// Подсказка под полем имени: во что превратится имя в конфиге.
function wireRuleSetNameHint(inputId, hintId, isFile) {
  const input = document.getElementById(inputId);
  const hint = document.getElementById(hintId);
  if (!input || !hint || input.dataset.nameHintWired === "true") return;
  input.dataset.nameHintWired = "true";
  const update = () => {
    const msg = input.readOnly ? "" : ruleSetNameProblem(input.value, isFile);
    hint.textContent = msg;
    hint.dataset.tone = msg && !effectiveRuleSetName(input.value, isFile) ? "error" : (msg ? "warn" : "");
  };
  input.addEventListener("input", update);
  input.addEventListener("focus", update);
  update();
}

// ─── Что зависит от файлов на других страницах ───
// Провайдеры из AWG-конфигов и proxies_mount: имя провайдера — имя файла.
function fileProviderNames(type) {
  const strip = type === "awg" ? /\.conf$/i : /\.(ya?ml)$/i;
  const keep = type === "awg" ? /\.conf$/i : /\.(ya?ml)$/i;
  return LiveFiles.names(type).filter((f) => keep.test(f)).map((f) => f.replace(strip, ""));
}

function startupProviderNames(type) {
  const s = LiveFiles.readStartup();
  const before = s && s[type];
  if (!before) return [];
  const strip = type === "awg" ? /\.conf$/i : /\.(ya?ml)$/i;
  return Object.keys(before).filter((f) => strip.test(f)).map((f) => f.replace(strip, ""));
}

// Группы из файлов rule_set_list: new-файл даёт новую группу, удалённый —
// убирает её, если у неё нет своих настроек (иначе предупреждаем).
function syncRuleSetFileGroups() {
  if (!document.getElementById("groupPanes") || !LiveFiles.current.ruleset) return;
  const live = (LiveFiles.current.ruleset || []).filter((f) => f.size > 0);
  const liveNames = new Map(live.map((f) => [effectiveRuleSetName(f.file), f.file]).filter(([n]) => n));
  // появились после старта
  liveNames.forEach((file, name) => {
    if ([...document.querySelectorAll(".group-pane")].some((p) => !p.closest("template") && p.dataset.group === name)) return;
    addGroupPane(name, "", { source: "ruleset", kind: "mount", ref: file });
  });
  // файл удалён
  document.querySelectorAll('.group-pane[data-source="ruleset"][data-source-kind="mount"]').forEach((pane) => {
    if (pane.closest("template")) return;
    if (liveNames.has(pane.dataset.group)) {
      pane.classList.remove("source-gone");
      const w = pane.querySelector(":scope > .source-gone-note");
      if (w) w.remove();
      return;
    }
    if (!groupHasCustomParams(pane)) {
      const btn = findGroupButton(pane.dataset.group);
      if (btn) btn.remove();
      const wasActive = pane.classList.contains("active");
      pane.remove();
      if (wasActive) {
        const next = document.querySelector(".group-list button[data-group]");
        if (next) switchGroupPane(next.dataset.group);
      }
      return;
    }
    pane.classList.add("source-gone");
    if (!pane.querySelector(":scope > .source-gone-note")) {
      const note = document.createElement("div");
      note.className = "notice notice-warn source-gone-note";
      note.innerHTML = "<b>Файл набора удалён</b><span>Группа держится на файле <code>" +
        escapeAttr(pane.dataset.sourceRef || "") + "</code>, а его на диске уже нет. После перезапуска её не станет; настройки ниже можно очистить.</span>";
      const head = pane.querySelector(":scope > .group-pane-head");
      pane.insertBefore(note, head ? head.nextSibling : pane.firstChild);
    }
  });
}

// Всё, что строится из списка известных провайдеров, — перестроить.
function refreshProviderConsumers() {
  document.querySelectorAll(".group-pane").forEach((pane) => {
    if (pane.closest("template")) return;
    if (typeof buildGroupChips === "function") buildGroupChips(pane);
  });
  if (typeof quickSiteRender === "function" && document.getElementById("quickSiteTargets")) quickSiteRender();
  document.querySelectorAll('.field-validated[data-validate="use"] input').forEach((input) => {
    if (typeof validateUseInput === "function") validateUseInput(input);
  });
  if (typeof refreshAllBadges === "function") refreshAllBadges();
}

// Список имён наборов для предпросмотра правил на странице «Правила и сайты».
function syncRulesPreviewMounts() {
  const ta = document.getElementById("rulesPreviewMounts");
  if (!ta || !LiveFiles.current.ruleset) return;
  ta.value = (LiveFiles.current.ruleset || []).filter((f) => f.size > 0)
    .map((f) => effectiveRuleSetName(f.file)).filter(Boolean).join("\n");
  if (typeof renderRulesPreview === "function") renderRulesPreview();
}

function initLiveFiles() {
  wireRuleSetNameHint("fileEditName", "fileEditNameHint", true);
  wireRuleSetNameHint("ruleSetModalName", "ruleSetModalNameHint", false);
  if (!LiveFiles.readStartup()) return;
  document.addEventListener("live-files", (e) => {
    const type = e.detail && e.detail.type;
    if (type === "awg" || type === "proxy") refreshProviderConsumers();
    if (type === "ruleset") {
      syncRuleSetFileGroups();
      syncRulesPreviewMounts();
    }
    if (typeof updatePendingCounter === "function") updatePendingCounter();
  });
  // Страницы, где файлы показываются списком, перестраиваются по диску.
  syncFileList("ruleset", document.querySelector(".mount-links.rule-set-grid"), addRuleSetFileRow).catch(() => {});
  syncFileList("fakebin", document.getElementById("fakebin-list"), addFakebinRow).catch(() => {});
  syncFileList("zlist", document.getElementById("zlist-list"), addZlistRow).catch(() => {});
  // Остальным нужен сам список: группы, чипсы, проверки состава, обзор.
  const need = new Set();
  if (document.getElementById("groupPanes") || document.getElementById("quickSiteTargets")) {
    need.add("awg"); need.add("proxy"); need.add("ruleset");
  }
  if (document.getElementById("rulesPreviewMounts")) need.add("ruleset");
  if (document.querySelector("[data-pending-step]")) Object.keys(FILE_TYPE_LABEL).forEach((t) => need.add(t));
  need.forEach((t) => {
    if (LiveFiles.mounted(t) && !LiveFiles.current[t]) LiveFiles.load(t).catch(() => {});
  });
}

function fetchFileList(type) {
  return fetch('/cgi-bin/list-files?type=' + encodeURIComponent(type), { cache: 'no-store' })
    .then((r) => {
      if (!r.ok) throw new Error('HTTP ' + r.status);
      return r.json();
    })
    .then((data) => {
      const files = data && data.ok ? (data.files || []) : [];
      LiveFiles.remember(type, files);
      return files;
    });
}

function setMountListEmpty(wrap) {
  const empty = document.createElement('div');
  empty.className = 'empty';
  empty.textContent = 'Файлов пока нет.';
  wrap.appendChild(empty);
}

function refreshProxyFileList() {
  const wrap = document.getElementById('proxy-mount-links');
  if (!wrap) return Promise.resolve();
  return fetchFileList('proxy').then((files) => {
    wrap.replaceChildren();
    files.forEach((file) => addProxyFileRow(file.file, file.size));
    if (!files.length) setMountListEmpty(wrap);
    markFileRows(wrap, 'proxy');
  });
}

function resetProxyValidateResult() {
  const box = document.getElementById("proxyValidateResult");
  if (!box) return;
  box.hidden = true;
  box.className = "validate-result";
  box.textContent = "";
}

function mountedCardDisplayName(row, fallback) {
  const label = row?.querySelector(".mount-link-title span")?.textContent?.trim();
  return label || fallback;
}

function editProxyFile(btn) {
  const row = btn.closest(".proxy-file");
  if (!row) return;
  proxyEditName = row.dataset.file;
  const displayName = mountedCardDisplayName(row, proxyEditName.replace(/\.(yaml|yml|conf)$/, ''));
  const titleEl = document.getElementById("proxyEditTitle");
  if (titleEl) titleEl.textContent = displayName;
  const nameEl = document.getElementById("proxyEditName");
  if (nameEl) { nameEl.value = displayName; nameEl.readOnly = true; }
  const tplRow = document.getElementById("proxyTemplateRow");
  if (tplRow) tplRow.style.display = "none";
  resetProxyValidateResult();
  fetch('/cgi-bin/read-file?file=' + encodeURIComponent(proxyEditName) + '&type=proxy')
    .then((r) => { if (!r.ok) throw new Error(r.statusText); return r.text(); })
    .then((text) => {
      const plainEl = document.getElementById("proxyEditPlain");
      if (plainEl) plainEl.value = text;
      document.getElementById("proxyEditModal").hidden = false;
    })
    .catch((e) => alert('Не удалось прочитать файл: ' + e.message));
}

function createProxyFile() {
  proxyEditName = "";
  const titleEl = document.getElementById("proxyEditTitle");
  if (titleEl) titleEl.textContent = "Новый файл";
  const nameEl = document.getElementById("proxyEditName");
  if (nameEl) { nameEl.value = ""; nameEl.readOnly = false; nameEl.focus(); }
  const plainEl = document.getElementById("proxyEditPlain");
  if (plainEl) plainEl.value = "";
  const tplRow = document.getElementById("proxyTemplateRow");
  if (tplRow) tplRow.style.display = "";
  const tplSel = document.getElementById("proxyTemplateSelect");
  if (tplSel) tplSel.value = "";
  resetProxyValidateResult();
  document.getElementById("proxyEditModal").hidden = false;
}

function closeProxyFileModal() {
  document.getElementById("proxyEditModal").hidden = true;
  proxyEditName = "";
  resetProxyValidateResult();
}

function loadProxyTemplate() {
  const sel = document.getElementById("proxyTemplateSelect");
  const plainEl = document.getElementById("proxyEditPlain");
  if (!sel || !plainEl) return;
  const tpl = sel.value;
  if (!tpl) { alert("Сначала выберите шаблон в списке"); return; }
  if (plainEl.value.trim() && !window.confirm("Заменить текущее содержимое выбранным шаблоном?")) return;
  fetch('templates/proxy/' + encodeURIComponent(tpl) + '.yaml')
    .then((r) => { if (!r.ok) throw new Error("HTTP " + r.status); return r.text(); })
    .then((text) => { plainEl.value = text; resetProxyValidateResult(); })
    .catch((e) => alert('Не удалось загрузить шаблон: ' + e.message));
}

function showProxyValidateResult(ok, message) {
  const box = document.getElementById("proxyValidateResult");
  if (!box) return;
  box.hidden = false;
  box.className = "validate-result " + (ok ? "validate-ok" : "validate-fail");
  box.textContent = message;
}

function decodeB64Utf8(b64) {
  if (!b64) return "";
  try {
    const bin = atob(b64);
    // Convert binary string to UTF-8
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    if (typeof TextDecoder !== "undefined") {
      return new TextDecoder("utf-8").decode(bytes);
    }
    return decodeURIComponent(escape(bin));
  } catch (e) {
    return "[не удалось декодировать base64: " + e.message + "]";
  }
}

function validateProxyYaml() {
  const plainEl = document.getElementById("proxyEditPlain");
  if (!plainEl) return Promise.resolve(false);
  const yaml = plainEl.value;
  if (!yaml.trim()) {
    showProxyValidateResult(false, "Пустое содержимое");
    return Promise.resolve(false);
  }
  showProxyValidateResult(true, "Проверка через mihomo -t…");
  const b64 = btoa(unescape(encodeURIComponent(yaml)));
  return fetch('/cgi-bin/validate-proxy', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: 'b64=' + encodeURIComponent(b64)
  })
    .then((r) => r.text())
    .then((text) => {
      let data;
      try { data = JSON.parse(text); }
      catch (e) {
        showProxyValidateResult(false, "Сервер вернул не-JSON:\n" + text.slice(0, 4000));
        return false;
      }
      const output = decodeB64Utf8(data.output_b64) || decodeB64Utf8(data.error_b64);
      if (data && data.ok) {
        showProxyValidateResult(true, "OK — mihomo -t прошёл успешно.\n" + output);
        return true;
      }
      showProxyValidateResult(false, "Ошибка валидации:\n" + (output || "неизвестно"));
      return false;
    })
    .catch((e) => {
      showProxyValidateResult(false, "Сеть/CGI: " + e);
      return false;
    });
}

function extractProxyNames(yamlText) {
  const out = [];
  const lines = yamlText.split(/\r?\n/);
  const re = /^\s*-?\s*name:\s*(.+?)\s*$/;
  for (const line of lines) {
    const m = re.exec(line);
    if (m) {
      let v = m[1];
      v = v.replace(/^['"]/, "").replace(/['"]$/, "");
      if (v) out.push(v);
    }
  }
  return out;
}

function fetchProxyList() {
  return fetch('/cgi-bin/list-files?type=proxy')
    .then((r) => r.json())
    .catch(() => ({ ok: false, files: [] }));
}

function saveProxyFileModal() {
  const nameEl = document.getElementById("proxyEditName");
  const plainEl = document.getElementById("proxyEditPlain");
  if (!plainEl || !nameEl) return;
  const name = nameEl.value.trim();
  if (!name) { alert("Укажите имя файла"); return; }
  const isNew = !nameEl.readOnly;
  const fileName = isNew ? (name.endsWith(".yaml") || name.endsWith(".yml") ? name : name + ".yaml") : proxyEditName;
  const newNames = extractProxyNames(plainEl.value);

  fetchProxyList()
    .then((data) => {
      const existing = (data && data.files) || [];
      // Filename uniqueness (only for new file)
      if (isNew && existing.some((f) => f.file === fileName)) {
        throw new Error("Файл с именем " + fileName + " уже существует");
      }
      // Proxy `name:` uniqueness — across other files
      const collisions = [];
      const ownFile = isNew ? null : fileName;
      for (const f of existing) {
        if (ownFile && f.file === ownFile) continue;
        if (!f.name) continue;
        for (const n of f.name.split(",")) {
          if (n && newNames.includes(n)) collisions.push(n + " (в файле " + f.file + ")");
        }
      }
      if (collisions.length) throw new Error("Конфликт имён proxy:\n" + collisions.join("\n"));

      // Run mihomo -t validation
      return validateProxyYaml();
    })
    .then((valid) => {
      if (!valid) throw new Error("Валидация не пройдена — сохранение отменено");
      const b64 = btoa(unescape(encodeURIComponent(plainEl.value)));
      return fetch('/cgi-bin/save-file', {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: 'file=' + encodeURIComponent(fileName) + '&b64=' + encodeURIComponent(b64) + '&type=proxy'
      }).then((r) => r.text());
    })
    .then((text) => {
      if (text.trim() === "OK") {
        closeProxyFileModal();
        return refreshProxyFileList();
      } else {
        alert('Ошибка сохранения: ' + text);
      }
    })
    .catch((e) => alert(e.message || String(e)));
}

function deleteProxyFile(btn) {
  const row = btn.closest(".proxy-file");
  if (!row) return;
  const name = row.dataset.file;
  if (!window.confirm("Удалить файл " + displayFileName(name.replace(/\.(yaml|yml|conf)$/, '')) + "?")) return;
  row.remove();
  deleteFileRequest(name, 'proxy')
    .then((r) => r.text())
    .then((text) => {
      if (text.trim() !== "OK") {
        alert('Ошибка удаления: ' + text);
      }
    })
    .catch((e) => alert('Ошибка сети: ' + e));
}

// ===== AWG conf editor =====

let awgEditName = "";

function addAwgFileRow(name, size) {
  const wrap = document.getElementById("awg-mount-links");
  if (!wrap) return;
  const empty = wrap.querySelector(".empty");
  if (empty) empty.remove();
  const existing = wrap.querySelector('.awg-file[data-file="' + name.replace(/"/g, '\\"') + '"]');
  if (existing) existing.remove();
  const div = document.createElement("div");
  div.className = "mount-link awg-file";
  div.dataset.file = name;
  const anchor = yamlAnchorForFile(name);
  div.dataset.anchor = anchor;
  const displayName = name.replace(/\.conf$/, '');
  div.innerHTML = `<a class="mount-link-title" href="yaml.html#${encodeURIComponent(anchor)}"><span>${escapeAttr(displayName)}</span><small>${size} bytes</small></a><div class="file-actions"><button type="button" onclick="editAwgFile(this)" title="Редактировать">&#9998;</button><button type="button" onclick="deleteAwgFile(this)" title="Удалить">&#10005;</button></div>`;
  wrap.appendChild(div);
}

function uploadAwgConf() {
  const input = document.getElementById("awgUpload");
  if (!input || !input.files || !input.files.length) return;
  const file = input.files[0];
  if (!/\.conf$/i.test(file.name)) {
    alert("Ожидается файл с расширением .conf");
    input.value = ""; return;
  }
  const reader = new FileReader();
  reader.onload = function () {
    const data = String(reader.result || "");
    const idx = data.indexOf(",");
    const b64 = idx >= 0 ? data.slice(idx + 1) : "";
    if (!b64) { alert("Не удалось прочитать файл"); return; }
    fetch('/cgi-bin/list-files?type=awg').then((r) => r.json()).then((listData) => {
      const existing = (listData && listData.files) || [];
      if (existing.some((f) => f.file === file.name) && !window.confirm("Файл " + file.name + " существует. Перезаписать?")) {
        input.value = ""; return;
      }
      return fetch('/cgi-bin/save-file', {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: 'file=' + encodeURIComponent(file.name) + '&b64=' + encodeURIComponent(b64) + '&type=awg'
      })
        .then((r) => r.text())
        .then((text) => {
          if (text.trim() === "OK") {
            input.value = "";
            return refreshAwgFileList();
          } else {
            alert('Ошибка загрузки: ' + text);
          }
        });
    }).catch((e) => alert('Ошибка сети: ' + e));
  };
  reader.onerror = function () { alert("Ошибка чтения файла"); };
  reader.readAsDataURL(file);
}

function refreshAwgFileList() {
  const wrap = document.getElementById('awg-mount-links');
  if (!wrap) return Promise.resolve();
  return fetchFileList('awg').then((files) => {
    wrap.replaceChildren();
    files.forEach((file) => addAwgFileRow(file.file, file.size));
    if (!files.length) setMountListEmpty(wrap);
    markFileRows(wrap, 'awg');
  });
}

function uploadProxyYaml() {
  const input = document.getElementById("proxyUpload");
  if (!input || !input.files || !input.files.length) return;
  const file = input.files[0];
  if (!/\.(yaml|yml)$/i.test(file.name)) {
    alert("Ожидается файл с расширением .yaml или .yml");
    input.value = ""; return;
  }
  const reader = new FileReader();
  reader.onload = function () {
    const data = String(reader.result || "");
    const idx = data.indexOf(",");
    const b64 = idx >= 0 ? data.slice(idx + 1) : "";
    if (!b64) { alert("Не удалось прочитать файл"); return; }
    fetch('/cgi-bin/list-files?type=proxy').then((r) => r.json()).then((listData) => {
      const existing = (listData && listData.files) || [];
      if (existing.some((f) => f.file === file.name) && !window.confirm("Файл " + file.name + " существует. Перезаписать?")) {
        input.value = ""; return;
      }
      return fetch('/cgi-bin/save-file', {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: 'file=' + encodeURIComponent(file.name) + '&b64=' + encodeURIComponent(b64) + '&type=proxy'
      })
        .then((r) => r.text())
        .then((text) => {
          if (text.trim() === "OK") {
            // Replace existing row or add new
            const wrap = document.getElementById("proxy-mount-links");
            const existingRow = wrap && wrap.querySelector('.proxy-file[data-file="' + file.name.replace(/"/g, '\\"') + '"]');
            if (existingRow) existingRow.remove();
            addProxyFileRow(file.name, file.size);
            input.value = "";
            return refreshProxyFileList();
          } else {
            alert('Ошибка загрузки: ' + text);
          }
        });
    }).catch((e) => alert('Ошибка сети: ' + e));
  };
  reader.onerror = function () { alert("Ошибка чтения файла"); };
  reader.readAsDataURL(file);
}

function editAwgFile(btn) {
  const row = btn.closest(".awg-file");
  if (!row) return;
  awgEditName = row.dataset.file;
  const displayName = mountedCardDisplayName(row, awgEditName.replace(/\.conf$/, ''));
  const titleEl = document.getElementById("awgEditTitle");
  if (titleEl) titleEl.textContent = displayName;
  const nameEl = document.getElementById("awgEditName");
  if (nameEl) { nameEl.value = displayName; nameEl.readOnly = true; }
  const tplRow = document.getElementById("awgTemplateRow");
  if (tplRow) tplRow.style.display = "none";
  fetch('/cgi-bin/read-file?file=' + encodeURIComponent(awgEditName) + '&type=awg')
    .then((r) => { if (!r.ok) throw new Error(r.statusText); return r.text(); })
    .then((text) => {
      const plainEl = document.getElementById("awgEditPlain");
      if (plainEl) plainEl.value = text;
      document.getElementById("awgEditModal").hidden = false;
    })
    .catch((e) => alert('Не удалось прочитать файл: ' + e.message));
}

function createAwgFile() {
  awgEditName = "";
  const titleEl = document.getElementById("awgEditTitle");
  if (titleEl) titleEl.textContent = "Новый AWG config";
  const nameEl = document.getElementById("awgEditName");
  if (nameEl) { nameEl.value = ""; nameEl.readOnly = false; nameEl.focus(); }
  const plainEl = document.getElementById("awgEditPlain");
  if (plainEl) plainEl.value = "";
  const tplRow = document.getElementById("awgTemplateRow");
  if (tplRow) tplRow.style.display = "";
  document.getElementById("awgEditModal").hidden = false;
}

function closeAwgFileModal() {
  document.getElementById("awgEditModal").hidden = true;
  awgEditName = "";
}

function loadAwgTemplate() {
  const plainEl = document.getElementById("awgEditPlain");
  if (!plainEl) return;
  if (plainEl.value.trim() && !window.confirm("Заменить текущее содержимое шаблоном?")) return;
  fetch('templates/awg.conf')
    .then((r) => { if (!r.ok) throw new Error("HTTP " + r.status); return r.text(); })
    .then((text) => { plainEl.value = text; })
    .catch((e) => alert('Не удалось загрузить шаблон: ' + e.message));
}

function saveAwgFileModal() {
  const nameEl = document.getElementById("awgEditName");
  const plainEl = document.getElementById("awgEditPlain");
  if (!plainEl || !nameEl) return;
  const name = nameEl.value.trim();
  if (!name) { alert("Укажите имя файла"); return; }
  const isNew = !nameEl.readOnly;
  const fileName = isNew ? (name.endsWith(".conf") ? name : name + ".conf") : awgEditName;

  // Filename uniqueness for new files
  const checkPromise = isNew
    ? fetch('/cgi-bin/list-files?type=awg').then((r) => r.json()).then((data) => {
        const existing = (data && data.files) || [];
        if (existing.some((f) => f.file === fileName)) {
          throw new Error("Файл с именем " + fileName + " уже существует");
        }
      })
    : Promise.resolve();

  checkPromise
    .then(() => {
      const b64 = btoa(unescape(encodeURIComponent(plainEl.value)));
      return fetch('/cgi-bin/save-file', {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: 'file=' + encodeURIComponent(fileName) + '&b64=' + encodeURIComponent(b64) + '&type=awg'
      }).then((r) => r.text());
    })
    .then((text) => {
      if (text.trim() === "OK") {
        closeAwgFileModal();
        return refreshAwgFileList();
      } else {
        alert('Ошибка сохранения: ' + text);
      }
    })
    .catch((e) => alert(e.message || String(e)));
}

function deleteAwgFile(btn) {
  const row = btn.closest(".awg-file");
  if (!row) return;
  const name = row.dataset.file;
  if (!window.confirm("Удалить файл " + displayFileName(name.replace(/\.conf$/, '')) + "?")) return;
  row.remove();
  deleteFileRequest(name, 'awg')
    .then((r) => r.text())
    .then((text) => {
      if (text.trim() !== "OK") {
        alert('Ошибка удаления: ' + text);
      }
    })
    .catch((e) => alert('Ошибка сети: ' + e));
}

// ===== TrustTunnel/OpenVPN mounted config editors =====

const mountedConfigMeta = {
  trusttunnel: {
    rowClass: "trusttunnel-file",
    linksId: "trusttunnel-mount-links",
    editModalId: "trusttunnelEditModal",
    editTitleId: "trusttunnelEditTitle",
    editNameId: "trusttunnelEditName",
    editPlainId: "trusttunnelEditPlain",
    templateRowId: "trusttunnelTemplateRow",
    uploadId: "trustTunnelUpload",
    ext: ".toml",
    extRe: /\.toml$/i,
    stripRe: /\.toml$/i,
    templateUrl: "templates/trusttunnel.toml",
    titleNew: "Новый TrustTunnel config",
    expected: "Ожидается файл с расширением .toml"
  },
  openvpn: {
    rowClass: "openvpn-file",
    linksId: "openvpn-mount-links",
    editModalId: "openvpnEditModal",
    editTitleId: "openvpnEditTitle",
    editNameId: "openvpnEditName",
    editPlainId: "openvpnEditPlain",
    templateRowId: "openvpnTemplateRow",
    uploadId: "openVpnUpload",
    ext: ".ovpn",
    extRe: /\.(ovpn|conf)$/i,
    stripRe: /\.(ovpn|conf)$/i,
    templateUrl: "templates/openvpn.conf",
    titleNew: "Новый OpenVPN config",
    expected: "Ожидается файл с расширением .ovpn или .conf"
  }
};
const mountedConfigEditName = { trusttunnel: "", openvpn: "" };

function addMountedConfigRow(type, name, size) {
  const meta = mountedConfigMeta[type];
  const wrap = document.getElementById(meta.linksId);
  if (!wrap) return;
  const empty = wrap.querySelector(".empty");
  if (empty) empty.remove();
  const existing = wrap.querySelector("." + meta.rowClass + '[data-file="' + name.replace(/"/g, '\\"') + '"]');
  if (existing) existing.remove();
  const div = document.createElement("div");
  div.className = "mount-link " + meta.rowClass;
  div.dataset.file = name;
  const anchor = yamlAnchorForFile(name);
  div.dataset.anchor = anchor;
  const displayName = name.replace(meta.stripRe, "");
  div.innerHTML = `<a class="mount-link-title" href="yaml.html#${encodeURIComponent(anchor)}"><span>${escapeAttr(displayName)}</span><small>${size} bytes</small></a><div class="file-actions"><button type="button" onclick="${type === "trusttunnel" ? "editTrustTunnelFile" : "editOpenVpnFile"}(this)" title="Редактировать">&#9998;</button><button type="button" onclick="${type === "trusttunnel" ? "deleteTrustTunnelFile" : "deleteOpenVpnFile"}(this)" title="Удалить">&#10005;</button></div>`;
  wrap.appendChild(div);
}

function uploadMountedConfig(type) {
  const meta = mountedConfigMeta[type];
  const input = document.getElementById(meta.uploadId);
  if (!input || !input.files || !input.files.length) return;
  const file = input.files[0];
  if (!meta.extRe.test(file.name)) {
    alert(meta.expected);
    input.value = ""; return;
  }
  const reader = new FileReader();
  reader.onload = function () {
    const data = String(reader.result || "");
    const idx = data.indexOf(",");
    const b64 = idx >= 0 ? data.slice(idx + 1) : "";
    if (!b64) { alert("Не удалось прочитать файл"); return; }
    fetch('/cgi-bin/list-files?type=' + encodeURIComponent(type)).then((r) => r.json()).then((listData) => {
      const existing = (listData && listData.files) || [];
      if (existing.some((f) => f.file === file.name) && !window.confirm("Файл " + file.name + " существует. Перезаписать?")) {
        input.value = ""; return;
      }
      return fetch('/cgi-bin/save-file', {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: 'file=' + encodeURIComponent(file.name) + '&b64=' + encodeURIComponent(b64) + '&type=' + encodeURIComponent(type)
      })
        .then((r) => r.text())
        .then((text) => {
          if (text.trim() === "OK") {
            input.value = "";
            return refreshMountedConfigList(type);
          } else {
            alert('Ошибка загрузки: ' + text);
          }
        });
    }).catch((e) => alert('Ошибка сети: ' + e));
  };
  reader.onerror = function () { alert("Ошибка чтения файла"); };
  reader.readAsDataURL(file);
}

function refreshMountedConfigList(type) {
  const meta = mountedConfigMeta[type];
  const wrap = meta && document.getElementById(meta.linksId);
  if (!wrap) return Promise.resolve();
  return fetchFileList(type).then((files) => {
    wrap.replaceChildren();
    files.forEach((file) => addMountedConfigRow(type, file.file, file.size));
    if (!files.length) setMountListEmpty(wrap);
    markFileRows(wrap, type);
  });
}

function initProviderMountLists() {
  if (!document.getElementById('proxy-mount-links')) return;
  refreshProxyFileList().catch(() => {});
  refreshAwgFileList().catch(() => {});
  refreshMountedConfigList('trusttunnel').catch(() => {});
  refreshMountedConfigList('openvpn').catch(() => {});
}

function editMountedConfigFile(type, btn) {
  const meta = mountedConfigMeta[type];
  const row = btn.closest("." + meta.rowClass);
  if (!row) return;
  mountedConfigEditName[type] = row.dataset.file;
  const displayName = mountedCardDisplayName(row, mountedConfigEditName[type].replace(meta.stripRe, ""));
  const titleEl = document.getElementById(meta.editTitleId);
  if (titleEl) titleEl.textContent = displayName;
  const nameEl = document.getElementById(meta.editNameId);
  if (nameEl) { nameEl.value = displayName; nameEl.readOnly = true; }
  const tplRow = document.getElementById(meta.templateRowId);
  if (tplRow) tplRow.style.display = "none";
  fetch('/cgi-bin/read-file?file=' + encodeURIComponent(mountedConfigEditName[type]) + '&type=' + encodeURIComponent(type))
    .then((r) => { if (!r.ok) throw new Error(r.statusText); return r.text(); })
    .then((text) => {
      const plainEl = document.getElementById(meta.editPlainId);
      if (plainEl) plainEl.value = text;
      document.getElementById(meta.editModalId).hidden = false;
    })
    .catch((e) => alert('Не удалось прочитать файл: ' + e.message));
}

function createMountedConfigFile(type) {
  const meta = mountedConfigMeta[type];
  mountedConfigEditName[type] = "";
  const titleEl = document.getElementById(meta.editTitleId);
  if (titleEl) titleEl.textContent = meta.titleNew;
  const nameEl = document.getElementById(meta.editNameId);
  if (nameEl) { nameEl.value = ""; nameEl.readOnly = false; nameEl.focus(); }
  const plainEl = document.getElementById(meta.editPlainId);
  if (plainEl) plainEl.value = "";
  const tplRow = document.getElementById(meta.templateRowId);
  if (tplRow) tplRow.style.display = "";
  document.getElementById(meta.editModalId).hidden = false;
}

function closeMountedConfigModal(type) {
  const meta = mountedConfigMeta[type];
  document.getElementById(meta.editModalId).hidden = true;
  mountedConfigEditName[type] = "";
}

function loadMountedConfigTemplate(type) {
  const meta = mountedConfigMeta[type];
  const plainEl = document.getElementById(meta.editPlainId);
  if (!plainEl) return;
  if (plainEl.value.trim() && !window.confirm("Заменить текущее содержимое шаблоном?")) return;
  fetch(meta.templateUrl)
    .then((r) => { if (!r.ok) throw new Error("HTTP " + r.status); return r.text(); })
    .then((text) => { plainEl.value = text; })
    .catch((e) => alert('Не удалось загрузить шаблон: ' + e.message));
}

function saveMountedConfigModal(type) {
  const meta = mountedConfigMeta[type];
  const nameEl = document.getElementById(meta.editNameId);
  const plainEl = document.getElementById(meta.editPlainId);
  if (!plainEl || !nameEl) return;
  const name = nameEl.value.trim();
  if (!name) { alert("Укажите имя файла"); return; }
  const isNew = !nameEl.readOnly;
  const fileName = isNew ? (meta.extRe.test(name) ? name : name + meta.ext) : mountedConfigEditName[type];
  const checkPromise = isNew
    ? fetch('/cgi-bin/list-files?type=' + encodeURIComponent(type)).then((r) => r.json()).then((data) => {
        const existing = (data && data.files) || [];
        if (existing.some((f) => f.file === fileName)) {
          throw new Error("Файл с именем " + fileName + " уже существует");
        }
      })
    : Promise.resolve();

  checkPromise
    .then(() => {
      const b64 = btoa(unescape(encodeURIComponent(plainEl.value)));
      return fetch('/cgi-bin/save-file', {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: 'file=' + encodeURIComponent(fileName) + '&b64=' + encodeURIComponent(b64) + '&type=' + encodeURIComponent(type)
      }).then((r) => r.text());
    })
    .then((text) => {
      if (text.trim() === "OK") {
        closeMountedConfigModal(type);
        return refreshMountedConfigList(type);
      } else {
        alert('Ошибка сохранения: ' + text);
      }
    })
    .catch((e) => alert(e.message || String(e)));
}

function deleteMountedConfigFile(type, btn) {
  const meta = mountedConfigMeta[type];
  const row = btn.closest("." + meta.rowClass);
  if (!row) return;
  const name = row.dataset.file;
  if (!window.confirm("Удалить файл " + displayFileName(name.replace(meta.stripRe, "")) + "?")) return;
  row.remove();
  deleteFileRequest(name, type)
    .then((r) => r.text())
    .then((text) => {
      if (text.trim() !== "OK") {
        alert('Ошибка удаления: ' + text);
      }
    })
    .catch((e) => alert('Ошибка сети: ' + e));
}

function uploadTrustTunnelToml() { uploadMountedConfig("trusttunnel"); }
function editTrustTunnelFile(btn) { editMountedConfigFile("trusttunnel", btn); }
function createTrustTunnelFile() { createMountedConfigFile("trusttunnel"); }
function closeTrustTunnelFileModal() { closeMountedConfigModal("trusttunnel"); }
function loadTrustTunnelTemplate() { loadMountedConfigTemplate("trusttunnel"); }
function saveTrustTunnelFileModal() { saveMountedConfigModal("trusttunnel"); }
function deleteTrustTunnelFile(btn) { deleteMountedConfigFile("trusttunnel", btn); }

function uploadOpenVpnConfig() { uploadMountedConfig("openvpn"); }
function editOpenVpnFile(btn) { editMountedConfigFile("openvpn", btn); }
function createOpenVpnFile() { createMountedConfigFile("openvpn"); }
function closeOpenVpnFileModal() { closeMountedConfigModal("openvpn"); }
function loadOpenVpnTemplate() { loadMountedConfigTemplate("openvpn"); }
function saveOpenVpnFileModal() { saveMountedConfigModal("openvpn"); }
function deleteOpenVpnFile(btn) { deleteMountedConfigFile("openvpn", btn); }

// ===== /zapret-fakebin (binary upload) =====

function filterDpiList(input, listId) {
  const q = String(input.value || "").trim().toLowerCase();
  const id = listId || (input && input.dataset && input.dataset.list);
  const wrap = id ? document.getElementById(id) : null;
  if (!wrap) return;
  wrap.querySelectorAll(".mount-link").forEach((row) => {
    const name = (row.dataset.name || row.dataset.file || row.textContent || "").toLowerCase();
    if (!q || name.indexOf(q) !== -1) row.classList.remove("hidden");
    else row.classList.add("hidden");
  });
}

function addFakebinRow(name, size) {
  const wrap = document.getElementById("fakebin-list");
  if (!wrap) return;
  const empty = wrap.querySelector(".empty");
  if (empty) empty.remove();
  const div = document.createElement("div");
  div.className = "mount-link mount-link-compact fakebin-file";
  div.dataset.file = name;
  div.dataset.name = name.toLowerCase();
  const esc = escapeAttr(name);
  div.innerHTML = `<div class="mount-link-title"><span>${esc}</span><small>${size} bytes</small></div><div class="file-actions"><a href="/cgi-bin/read-file?type=fakebin&file=${encodeURIComponent(name)}" download="${esc}" title="Скачать">&#8681;</a><button type="button" onclick="deleteFakebin(this)" title="Удалить">&#10005;</button></div>`;
  wrap.appendChild(div);
}

function uploadFakebin() {
  const input = document.getElementById("fakebinUpload");
  if (!input || !input.files || !input.files.length) {
    alert("Выберите файл для загрузки");
    return;
  }
  const file = input.files[0];
  const reader = new FileReader();
  reader.onload = function () {
    // result is data URL: "data:...;base64,<b64>"
    const data = String(reader.result || "");
    const idx = data.indexOf(",");
    const b64 = idx >= 0 ? data.slice(idx + 1) : "";
    if (!b64) { alert("Не удалось прочитать файл"); return; }
    fetch('/cgi-bin/save-file', {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: 'file=' + encodeURIComponent(file.name) + '&b64=' + encodeURIComponent(b64) + '&type=fakebin'
    })
      .then((r) => r.text())
      .then((text) => {
        if (text.trim() === "OK") {
          input.value = "";
        } else {
          alert('Ошибка загрузки: ' + text);
        }
      })
      .catch((e) => alert('Ошибка сети: ' + e))
      .finally(() => resyncFileView("fakebin"));
  };
  reader.onerror = function () { alert("Ошибка чтения файла"); };
  reader.readAsDataURL(file);
}

function deleteFakebin(btn) {
  const row = btn.closest(".fakebin-file");
  if (!row) return;
  const name = row.dataset.file;
  if (!window.confirm("Удалить " + displayFileName(name) + "?")) return;
  row.remove();
  deleteFileRequest(name, 'fakebin')
    .then((r) => r.text())
    .then((text) => {
      if (text.trim() !== "OK") alert('Ошибка удаления: ' + text);
    })
    .catch((e) => alert('Ошибка сети: ' + e))
    .finally(() => resyncFileView("fakebin"));
}

// ===== /zapret-lists (text list editor) =====

let zlistEditName = "";

function addZlistRow(name, size) {
  const wrap = document.getElementById("zlist-list");
  if (!wrap) return;
  const empty = wrap.querySelector(".empty");
  if (empty) empty.remove();
  const div = document.createElement("div");
  div.className = "mount-link mount-link-compact zlist-file";
  div.dataset.file = name;
  div.dataset.name = name.toLowerCase();
  const esc = escapeAttr(name);
  div.innerHTML = `<div class="mount-link-title"><span>${esc}</span><small>${size} bytes</small></div><div class="file-actions"><button type="button" onclick="editZlistFile(this)" title="Редактировать">&#9998;</button><button type="button" onclick="deleteZlistFile(this)" title="Удалить">&#10005;</button></div>`;
  wrap.appendChild(div);
}

function editZlistFile(btn) {
  const row = btn.closest(".zlist-file");
  if (!row) return;
  zlistEditName = row.dataset.file;
  const titleEl = document.getElementById("zlistEditTitle");
  if (titleEl) titleEl.textContent = zlistEditName;
  const nameEl = document.getElementById("zlistEditName");
  if (nameEl) { nameEl.value = zlistEditName; nameEl.readOnly = true; }
  fetch('/cgi-bin/read-file?file=' + encodeURIComponent(zlistEditName) + '&type=zlist')
    .then((r) => { if (!r.ok) throw new Error(r.statusText); return r.text(); })
    .then((text) => {
      const plainEl = document.getElementById("zlistEditPlain");
      if (plainEl) plainEl.value = text;
      document.getElementById("zlistEditModal").hidden = false;
    })
    .catch((e) => alert('Не удалось прочитать файл: ' + e.message));
}

function createZlistFile() {
  zlistEditName = "";
  const titleEl = document.getElementById("zlistEditTitle");
  if (titleEl) titleEl.textContent = "Новый список";
  const nameEl = document.getElementById("zlistEditName");
  if (nameEl) { nameEl.value = ""; nameEl.readOnly = false; nameEl.focus(); }
  const plainEl = document.getElementById("zlistEditPlain");
  if (plainEl) plainEl.value = "";
  document.getElementById("zlistEditModal").hidden = false;
}

function closeZlistFileModal() {
  document.getElementById("zlistEditModal").hidden = true;
  zlistEditName = "";
}

function saveZlistFileModal() {
  const nameEl = document.getElementById("zlistEditName");
  const plainEl = document.getElementById("zlistEditPlain");
  if (!plainEl || !nameEl) return;
  const name = nameEl.value.trim();
  if (!name) { alert("Укажите имя файла"); return; }
  const isNew = !nameEl.readOnly;

  const checkPromise = isNew
    ? fetch('/cgi-bin/list-files?type=zlist').then((r) => r.json()).then((data) => {
        const existing = (data && data.files) || [];
        if (existing.some((f) => f.file === name)) {
          throw new Error("Файл с именем " + name + " уже существует");
        }
      })
    : Promise.resolve();

  checkPromise
    .then(() => {
      const b64 = btoa(unescape(encodeURIComponent(plainEl.value)));
      return fetch('/cgi-bin/save-file', {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: 'file=' + encodeURIComponent(name) + '&b64=' + encodeURIComponent(b64) + '&type=zlist'
      }).then((r) => r.text());
    })
    .then((text) => {
      if (text.trim() === "OK") {
        closeZlistFileModal();
      } else {
        alert('Ошибка сохранения: ' + text);
      }
    })
    .catch((e) => alert(e.message || String(e)))
    .finally(() => resyncFileView("zlist"));
}

function deleteZlistFile(btn) {
  const row = btn.closest(".zlist-file");
  if (!row) return;
  const name = row.dataset.file;
  if (!window.confirm("Удалить " + displayFileName(name) + "?")) return;
  row.remove();
  deleteFileRequest(name, 'zlist')
    .then((r) => r.text())
    .then((text) => {
      if (text.trim() !== "OK") alert('Ошибка удаления: ' + text);
    })
    .catch((e) => alert('Ошибка сети: ' + e))
    .finally(() => resyncFileView("zlist"));
}

function enhanceIndexedRows(root) {
  (root || document).querySelectorAll(".env-row[data-index]").forEach((row) => {
    ensureIndexedRowControls(row);
    wireIndexedRow(row);
    relabelIndexedRow(row);
  });
}

function addFakeIpFilterRow(idx, value) {
  const wrap = document.getElementById("fakeFilters");
  if (!wrap) return;
  let wanted = Number(idx);
  if (!Number.isInteger(wanted) || wanted < 1) wanted = nextFreeIndex(wrap, true);
  const busy = [...wrap.querySelectorAll("[data-index]")].some((row) => Number(row.dataset.index) === wanted);
  if (busy) wanted = nextFreeIndex(wrap, true);
  const key = fakeFilterName(wanted);
  const div = document.createElement("div");
  div.className = "env-row env-row-stack fake-filter-row";
  div.dataset.index = wanted;
  div.innerHTML = `
    <label><span>${key}</span><input name="${key}" value="${escapeAttr(value)}" placeholder="DOMAIN,www.youtube.com,real-ip"></label>
    <button type="button" onclick="removeEnvRow(this)">Удалить</button>
  `;
  wrap.appendChild(div);
  wireFieldEvents(div);
  ensureIndexedRowControls(div);
  sortIndexedRows(wrap);
}

function addPair(containerId, key) {
  const custom = window.prompt("ENV name", key);
  if (!custom) return;
  const wrap = document.getElementById(containerId);
  const div = document.createElement("div");
  div.className = "env-row";
  div.innerHTML = `<label><span>${custom}</span><input name="${custom}" placeholder="значение env"></label><button type="button" onclick="removeEnvRow(this)">Удалить</button>`;
  wrap.appendChild(div);
  wireFieldEvents(div);
}

function groupEnvPrefix(name) {
  return String(name || "").trim().replace(/-/g, "_").toUpperCase().replace(/[^A-Z0-9_]/g, "_");
}

function groupListValue() {
  const el = document.querySelector('input[name="GROUP"]');
  return el ? el.value.split(",").map((x) => x.trim()).filter(Boolean) : [];
}

function setGroupListValue(names) {
  const el = document.querySelector('input[name="GROUP"]');
  if (!el) return;
  el.value = [...new Set(names.filter((name) => name && name !== "DEFAULT" && name !== "GLOBAL" && name !== "DNS"))].join(",");
  rememberField(el);
}

function groupHasCustomParams(pane) {
  const prefix = pane?.dataset?.prefix;
  if (!prefix) return false;
  return [...pane.querySelectorAll("input[name], textarea[name], select[name]")].some((el) => {
    if (!el.name || el.name === "GROUP" || el.classList.contains("group-name-input")) return false;
    if (el.name.indexOf(prefix + "_") !== 0) return false;
    const state = el.closest(".field")?.querySelector(":scope > i, .field-meta i")?.textContent.trim();
    const saved = Store.get(envKey(el.name));
    const value = saved !== null ? saved : fieldValue(el);
    if (state === "set") return true;
    return value !== "" && value !== (el.dataset.default || "");
  });
}

function ruleSetSourceDeleted(pane) {
  const sourceEnv = pane?.dataset?.sourceEnv;
  if (!sourceEnv) return false;
  return originalWasPresent(sourceEnv) && (Store.get(envKey(sourceEnv)) || "") === "";
}

function demoteOrPromoteRuleSetGroups() {
  const names = groupListValue();
  let changed = false;
  document.querySelectorAll('.group-pane[data-source="ruleset"]').forEach((pane) => {
    const name = pane.dataset.group;
    const button = findGroupButton(name);
    const hasCustom = groupHasCustomParams(pane);
    if (ruleSetSourceDeleted(pane) && !hasCustom) {
      pane.remove();
      if (button) button.remove();
      const next = document.querySelector(".group-list button[data-group]");
      if (next && !document.querySelector(".group-pane.active")) switchGroupPane(next.dataset.group);
      changed = true;
      return;
    }
    const listed = names.includes(name);
    if (hasCustom && !listed) {
      names.push(name);
      changed = true;
    }
    if (!hasCustom && listed) {
      const idx = names.indexOf(name);
      if (idx >= 0) names.splice(idx, 1);
      changed = true;
    }
  });
  if (changed) setGroupListValue(names);
}

function switchGroupPane(name) {
  document.querySelectorAll(".group-pane").forEach((pane) => {
    const active = pane.dataset.group === name;
    pane.hidden = !active;
    pane.classList.toggle("active", active);
  });
  document.querySelectorAll(".group-list button[data-group]").forEach((btn) => {
    btn.classList.toggle("active", btn.dataset.group === name);
  });
}

function findGroupButton(name) {
  return [...document.querySelectorAll(".group-list button[data-group]")].find((btn) => btn.dataset.group === name);
}

// ===== Панель прокси-группы: секции, поля по типу, состав чипсами =====

// Какие поля ядро вообще читает при каждом type — повторяет блок proxy-groups
// в entrypoint.sh: default-selected пишется только для select, tolerance для
// url-test, strategy для load-balance. Остальное прячем, но из DOM не убираем,
// иначе уже заданное значение молча пропало бы при сохранении.
function applyGroupType(pane) {
  if (!pane) return;
  const sel = pane.querySelector("select[data-group-type]");
  const type = sel ? sel.value : "select";
  const sec = pane.querySelector('.group-sec[data-sec="pick"]');
  if (sec) sec.dataset.type = type;
  pane.querySelectorAll(".type-dep").forEach((box) => {
    const fits = box.dataset.whenType === type;
    // Заполненное поле не прячем, даже если текущий тип его не использует:
    // иначе заданное значение стало бы невидимым и неправимым, продолжая
    // при этом лежать в env.
    const filled = boxHasValue(box);
    box.hidden = !fits && !filled;
    box.classList.toggle("dep-inactive", !fits && filled);
  });
}

// Есть ли в блоке хоть одно непустое значение.
function boxHasValue(box) {
  return [...box.querySelectorAll("input[name], select[name], textarea[name]")]
    .some((el) => String(fieldValue(el) || "").trim() !== "");
}

// «Задано» здесь значит то же, что бейдж set у поля: либо env реально стоит на
// сервере, либо значение отличается от дефолта. Счётчик в заголовке нужен,
// чтобы свёрнутая секция не прятала настройки без следа.
function groupFieldConfigured(el) {
  if (!el.name || el.classList.contains("group-name-input")) return false;
  const box = el.closest(".field");
  const state = box?.querySelector(":scope > i, .field-meta i")?.textContent.trim();
  if (state === "set") return true;
  const saved = typeof Store !== "undefined" ? Store.get(envKey(el.name)) : null;
  const value = saved !== null && saved !== undefined ? saved : fieldValue(el);
  return value !== "" && value !== (el.dataset.default || "");
}

function updateGroupSectionCounts(pane) {
  if (!pane) return;
  pane.querySelectorAll(".group-sec, .group-sub").forEach((sec) => {
    const n = [...sec.querySelectorAll("input[name], select[name], textarea[name]")]
      .filter(groupFieldConfigured).length;
    let badge = sec.querySelector(":scope > .group-sec-head > .sec-count, :scope > summary > .sec-count");
    const host = sec.querySelector(":scope > .group-sec-head") || sec.querySelector(":scope > summary");
    if (!host) return;
    if (!badge) {
      badge = document.createElement("span");
      badge.className = "sec-count";
      host.appendChild(badge);
    }
    badge.textContent = n ? String(n) : "";
    badge.hidden = !n;
  });
}

// Состав группы одним списком: пользователю незачем знать, что провайдеры
// уезжают в use, а группы и DIRECT/REJECT — в proxies. Текстовые поля остаются
// рядом и продолжают работать для тех, кому удобнее вписать руками.
function groupChipTargets(pane) {
  const box = pane.querySelector('.chip-picker[data-picker="members"]');
  if (!box) return null;
  const proxies = pane.querySelector('input[name="' + box.dataset.proxies + '"]');
  const use = pane.querySelector('input[name="' + box.dataset.use + '"]');
  if (!proxies || !use) return null;
  return { box, proxies, use };
}

function listFromInput(input) {
  return (input.value || "").split(",").map((s) => s.trim()).filter(Boolean);
}

function writeListToInput(input, items) {
  input.value = items.join(",");
  input.dispatchEvent(new Event("input", { bubbles: true }));
  input.dispatchEvent(new Event("change", { bubbles: true }));
}

// Пустой use и use=none — противоположности, а без подсказки выглядели
// одинаково: ни одна чипса не выбрана. Пустой — это «все провайдеры» (или
// то, что задано в DEFAULT), none — «без провайдеров, только proxies».
// Поэтому режим показан двумя отдельными чипсами перед провайдерами, а снятие
// последнего провайдера больше не превращает группу молча во «все сразу».
function groupUseModeLabel(pane) {
  if (pane.dataset.group === "DNS") return "все провайдеры";
  const def = document.querySelector('#groupPanes [name="GROUP_USE"]');
  const v = def ? String(fieldValue(def) || "").trim() : "";
  if (v === "none") return "как в DEFAULT: без провайдеров";
  return v ? "как в DEFAULT" : "все провайдеры";
}

function buildGroupChips(pane) {
  const t = groupChipTargets(pane);
  if (!t) return;
  const self = pane.dataset.group;
  const groups = [...knownGroups()].filter((g) => g !== self && g !== "DEFAULT").sort();
  const providers = [...knownProviders()].sort();
  const specials = [...PROXIES_SPECIALS];
  const chip = (kind, name, label, cls) =>
    '<button type="button" class="chip' + (cls ? " " + cls : "") + '" aria-pressed="false" data-kind="' + kind +
    '" data-name="' + escapeAttr(name) + '">' + escapeAttr(label || name) + "</button>";
  const modes = chip("use-mode", "all", groupUseModeLabel(pane), "chip-mode") +
    chip("use-mode", "none", "без провайдеров", "chip-mode");
  const rows = [
    { title: "Провайдеры", kind: "use", names: providers, lead: modes,
      empty: "провайдеров пока нет — добавьте LINK, SUB_LINK, SOCKS или DPI" },
    { title: "Группы", kind: "proxies", names: groups, empty: "других групп пока нет" },
    { title: "Служебные", kind: "proxies", names: specials, empty: "" },
  ];
  t.box.innerHTML = rows.map((row) => {
    const chips = row.names.length
      ? row.names.map((n) => chip(row.kind, n)).join("")
      : '<span class="chip-empty">' + row.empty + "</span>";
    return '<div class="chip-row"><span class="chip-row-title">' + row.title + "</span>" +
      (row.lead || "") + chips + "</div>";
  }).join("");
  t.box.onclick = (e) => {
    const c = e.target.closest(".chip");
    if (!c) return;
    if (c.dataset.kind === "use-mode") {
      writeListToInput(t.use, c.dataset.name === "none" ? ["none"] : []);
    } else {
      const input = c.dataset.kind === "use" ? t.use : t.proxies;
      const name = c.dataset.name;
      const items = listFromInput(input).filter((x) => x !== "none");
      const idx = items.indexOf(name);
      if (idx >= 0) items.splice(idx, 1); else items.push(name);
      // Сняли последнего провайдера у группы, где их выбирали поштучно:
      // пустой use означал бы «все провайдеры». Оставляем none — «никого».
      if (c.dataset.kind === "use" && !items.length && idx >= 0) items.push("none");
      writeListToInput(input, items);
    }
    syncGroupChips(pane);
    updateGroupSectionCounts(pane);
  };
  syncGroupChips(pane);
}

function syncGroupChips(pane) {
  const t = groupChipTargets(pane);
  if (!t) return;
  const useList = listFromInput(t.use);
  const chosen = {
    use: new Set(useList),
    proxies: new Set(listFromInput(t.proxies)),
  };
  const mode = !useList.length ? "all" : (useList.length === 1 && useList[0] === "none" ? "none" : "");
  t.box.querySelectorAll(".chip").forEach((c) => {
    const on = c.dataset.kind === "use-mode" ? c.dataset.name === mode : chosen[c.dataset.kind].has(c.dataset.name);
    c.classList.toggle("on", on);
    c.setAttribute("aria-pressed", on ? "true" : "false");
  });
}

// ===== Сводка группы в списке слева =====
// Вместо префикса env («WORK_*») — то, что человеку нужно видеть сразу: как
// группа выбирает канал, из чего состоит и дойдёт ли она вообще до конфига.

const GROUP_TYPE_SHORT = {
  "select": "вручную",
  "url-test": "быстрейший",
  "fallback": "резерв",
  "load-balance": "балансировка",
};

// Условие entrypoint.sh (блок пользовательских групп): группа попадает в
// конфиг, только если у неё есть хоть один rule-ресурс или непустой _USE.
// Одни proxies её не спасают.
const GROUP_RESOURCE_SUFFIXES = ["GEOSITE", "GEOIP", "AS", "DOMAIN", "SUFFIX", "IPCIDR", "KEYWORD", "SRCIPCIDR", "DSCP"];

function paneValue(pane, name) {
  const el = pane.querySelector('[name="' + name + '"]');
  return el ? String(fieldValue(el) || "").trim() : "";
}

function groupSummary(pane) {
  const name = pane.dataset.group;
  const prefix = pane.dataset.prefix;
  if (name === "DEFAULT") return { text: "умолчания для всех групп", warn: "" };
  const typeSel = pane.querySelector("select[data-group-type]") ||
    pane.querySelector('select[name="' + prefix + '_TYPE"]');
  const type = typeSel ? typeSel.value : "select";
  const ownUse = paneValue(pane, prefix + "_USE");
  const ownProxies = paneValue(pane, prefix + "_PROXIES");
  // Как в entrypoint: пустые _USE и _PROXIES берутся из DEFAULT (GROUP_USE,
  // GROUP_PROXIES) — у всех, кроме DNS. Пустой use после этого означает не
  // «пусто», а «все провайдеры контейнера»; ничего — только явный none.
  const inherit = name !== "DNS";
  const fromDefault = (n) => {
    const el = document.querySelector('#groupPanes [name="' + n + '"]');
    return el ? String(fieldValue(el) || "").trim() : "";
  };
  const use = ownUse || (inherit ? fromDefault("GROUP_USE") : "");
  const proxies = ownProxies || (inherit ? fromDefault("GROUP_PROXIES") : "");
  const count = (v) => v.split(",").map((s) => s.trim()).filter((s) => s && s !== "none").length;
  let members;
  if (use === "none") members = count(proxies) ? count(proxies) + " в составе" : "пустой состав";
  else if (!use) members = "все провайдеры" + (count(proxies) ? " + " + count(proxies) : "");
  else members = (count(use) + count(proxies)) + " в составе";
  const text = (GROUP_TYPE_SHORT[type] || type) + " · " + members;

  if (name === "GLOBAL" || name === "DNS" || pane.dataset.source === "ruleset") return { text, warn: "" };
  const hasResource = GROUP_RESOURCE_SUFFIXES.some((s) => paneValue(pane, prefix + "_" + s) !== "");
  const hasUse = ownUse !== "";
  if (!hasResource && !hasUse) {
    return { text, warn: "не попадёт в конфиг: добавьте провайдера в состав или сайты в «Что направлять»" };
  }
  if (!hasResource) return { text, warn: "", note: "своих правил нет" };
  return { text, warn: "" };
}

function refreshGroupSummary(pane) {
  if (!pane || pane.closest("template")) return;
  const btn = findGroupButton(pane.dataset.group);
  if (!btn) return;
  const s = groupSummary(pane);
  let small = btn.querySelector("small");
  if (!small) {
    small = document.createElement("small");
    btn.insertBefore(small, btn.querySelector(".group-badges"));
  }
  small.textContent = s.note ? s.text + " · " + s.note : s.text;
  btn.classList.toggle("group-warn", !!s.warn);
  btn.title = s.warn ? "Внимание: группа " + s.warn : s.text;
  // то же предупреждение — внутри самой панели, где его можно исправить
  let banner = pane.querySelector(":scope > .group-warning");
  if (s.warn) {
    if (!banner) {
      banner = document.createElement("div");
      banner.className = "notice notice-warn group-warning";
      const head = pane.querySelector(":scope > .group-pane-head");
      pane.insertBefore(banner, head ? head.nextSibling : pane.firstChild);
    }
    banner.innerHTML = "<b>Группа не попадёт в конфиг</b><span>Entrypoint создаёт группу, только если у неё есть провайдер в составе (<code>use</code>) или хоть один сайт в «Что направлять в эту группу». Одних <code>proxies</code> для этого мало.</span>";
  } else if (banner) {
    banner.remove();
  }
}

function refreshAllGroupSummaries() {
  document.querySelectorAll(".group-pane").forEach(refreshGroupSummary);
}

// Единая точка: всё, что нужно живой панели группы, кроме переименования и
// валидаторов (они подключаются отдельно и для серверных панелей тоже).
function wireGroupPane(pane) {
  if (!pane || pane.dataset.groupWired === "true") return;
  pane.dataset.groupWired = "true";
  applyGroupType(pane);
  buildGroupChips(pane);
  updateGroupSectionCounts(pane);
  refreshGroupSummary(pane);
  const sel = pane.querySelector("select[data-group-type]");
  if (sel) sel.addEventListener("change", () => applyGroupType(pane));
  pane.addEventListener("input", (e) => {
    if (!e.target.name) return;
    const t = groupChipTargets(pane);
    if (t && (e.target === t.use || e.target === t.proxies)) syncGroupChips(pane);
    updateGroupSectionCounts(pane);
    refreshGroupSummary(pane);
  });
  pane.addEventListener("change", () => {
    updateGroupSectionCounts(pane);
    refreshGroupSummary(pane);
  });
}

// Новая группа собирается клонированием серверного шаблона: одна разметка на
// оба пути, поэтому созданная здесь панель не может отстать от серверной.
// opts.source === "ruleset": группа порождена файлом rule_set_list (или
// RULE_SET*_BASE64). Такие группы не пишутся в GROUP, их нельзя переименовать
// или удалить из панели — только через сам источник.
function addGroupPane(name, type, opts) {
  const fromRuleSet = !!(opts && opts.source === "ruleset");
  const clean = String(name || "").trim();
  if (!clean) return;
  if ([...document.querySelectorAll(".group-pane")].some((pane) => pane.dataset.group === clean)) {
    switchGroupPane(clean);
    return;
  }
  const tpl = document.getElementById("groupPaneTemplate");
  const list = document.getElementById("groupList");
  const panes = document.getElementById("groupPanes");
  if (!tpl || !list || !panes) return;
  const prefix = groupEnvPrefix(clean);
  if (!fromRuleSet) setGroupListValue([...groupListValue(), clean]);
  const btn = document.createElement("button");
  btn.type = "button";
  btn.dataset.group = clean;
  if (fromRuleSet) btn.dataset.source = "ruleset";
  btn.onclick = () => switchGroupPane(clean);
  btn.innerHTML = `<b>${escapeAttr(clean)}</b><small>${prefix}_*</small>`;
  list.insertBefore(btn, list.querySelector(".add-group-btn"));
  const holder = document.createElement("div");
  holder.innerHTML = tpl.innerHTML
    .split("__PREFIX__").join(prefix)
    .split("__NAME__").join(escapeAttr(clean));
  const pane = holder.querySelector(".group-pane");
  if (!pane) return;
  pane.hidden = true;
  if (fromRuleSet) {
    pane.dataset.source = "ruleset";
    pane.dataset.sourceKind = opts.kind || "mount";
    pane.dataset.sourceRef = opts.ref || "";
    const del = pane.querySelector(".group-delete");
    if (del) del.remove();
    const nameInput = pane.querySelector(".group-name-input");
    if (nameInput) nameInput.readOnly = true;
    const note = pane.querySelector(".group-pane-head small");
    if (note) {
      note.textContent = "Группа из файла rule_set_list/" + (opts.ref || "") +
        ". Файл создан после старта контейнера — в конфиге группа появится после перезапуска.";
    }
  }
  // У свежей группы ни одна env ещё не стоит на сервере: серверный шаблон
  // отрисовал статус «default», а правильный для неё — «new».
  pane.querySelectorAll(".field > i").forEach((el) => {
    if (el.closest(".group-pane-head")) return;
    const txt = el.textContent.trim();
    if (txt === "default" || txt === "set") el.textContent = "new";
  });
  panes.appendChild(pane);
  // На роутере этих env нет, так же как у строк из addRow. Без пометки
  // wireFieldEvents читал статус «new» как «есть на сервере», и каждая новая
  // группа порождала два десятка /container/envs/remove для несуществующих
  // переменных.
  pane.querySelectorAll("input[name], textarea[name], select[name]").forEach((el) => {
    el.dataset.fromDraft = "true";
  });
  wireFieldEvents(pane);
  // Тип из мастера выставляем уже после wireFieldEvents и с событием: иначе
  // значение осталось бы только в DOM, не попало бы в черновик и потерялось
  // при переходе между страницами — группа молча создалась бы с типом select.
  if (type) {
    const sel = pane.querySelector("select[data-group-type]");
    if (sel && sel.value !== type) {
      sel.value = type;
      sel.dispatchEvent(new Event("input", { bubbles: true }));
      sel.dispatchEvent(new Event("change", { bubbles: true }));
    }
  }
  // Без этого панель, собранная здесь, осталась бы без .field-meta: подсказка и
  // статус шли бы отдельными строками, а не парой «слева хинт, справа статус».
  if (typeof normalizeFieldMeta === "function") normalizeFieldMeta(pane);
  wireGroupRename(pane);
  wirePaneValidators(pane);
  wireGroupPane(pane);
  if (fromRuleSet) {
    // Её появление — следствие файла на диске, а не действия пользователя:
    // выбранную сейчас панель не перехватываем. Настройки такой группы
    // попадают в GROUP, только если их задали, — как у серверных.
    pane.querySelectorAll("input[name], textarea[name], select[name]").forEach((el) => {
      el.addEventListener("input", demoteOrPromoteRuleSetGroups);
      el.addEventListener("change", demoteOrPromoteRuleSetGroups);
    });
  } else {
    switchGroupPane(clean);
  }
  // Новая группа сразу должна засветиться в бейджах (модификация GROUP env
  // + добавленные originals). rememberField в setGroupListValue пишет в
  // localStorage без input-события, поэтому form-bubble listener мимо.
  if (typeof refreshAllBadges === "function") refreshAllBadges();
}

// ===== Мастер создания группы =====
// Пустая панель на два десятка полей ничего не подсказывает, поэтому сначала
// спрашиваем имя и сценарий, а тип проставляем сами.
function openNewGroupModal() {
  const modal = document.getElementById("newGroupModal");
  if (!modal) {
    const name = window.prompt("Group name", "");
    if (name) addGroupPane(name);
    return;
  }
  const input = document.getElementById("newGroupName");
  if (input) input.value = "";
  selectNewGroupKind(modal.querySelector(".group-kind-card") || null);
  const err = document.getElementById("newGroupError");
  if (err) err.textContent = "";
  modal.hidden = false;
  if (input) input.focus();
}

function closeNewGroupModal() {
  const modal = document.getElementById("newGroupModal");
  if (modal) modal.hidden = true;
}

function selectNewGroupKind(card) {
  const modal = document.getElementById("newGroupModal");
  if (!modal) return;
  modal.querySelectorAll(".group-kind-card").forEach((el) => {
    const on = el === card;
    el.classList.toggle("on", on);
    el.setAttribute("aria-pressed", on ? "true" : "false");
  });
}

function confirmNewGroup() {
  const modal = document.getElementById("newGroupModal");
  if (!modal) return;
  const input = document.getElementById("newGroupName");
  const err = document.getElementById("newGroupError");
  const clean = String(input?.value || "").trim();
  const show = (msg) => { if (err) err.textContent = msg; };
  if (!clean) return show("Введите имя группы.");
  // Имя становится префиксом env, поэтому те же ограничения, что у имён env.
  if (!/^[A-Za-z][A-Za-z0-9_-]*$/.test(clean)) {
    return show("Имя начинается с буквы и состоит из латиницы, цифр, дефиса и подчёркивания.");
  }
  if ([...document.querySelectorAll(".group-pane")].some((p) => p.dataset.group === clean)) {
    return show("Группа с таким именем уже есть.");
  }
  const card = modal.querySelector(".group-kind-card.on");
  closeNewGroupModal();
  addGroupPane(clean, card?.dataset.type || "select");
}

// Подцепляет валидаторы (use / proxies / exclude_type) к динамически созданной
// панели — initFieldValidators при загрузке страницы трогает только серверные
// поля, новые группы создаются позже.
function wirePaneValidators(pane) {
  const fns = {
    use: validateUseInput,
    proxies: validateProxiesInput,
    exclude_type: validateExcludeTypeInput,
    proxy_name: validateProxyNameInput,
  };
  pane.querySelectorAll(".field-validated").forEach((box) => {
    const kind = box.dataset.validate;
    const fn = fns[kind];
    if (!fn) return;
    const input = box.querySelector("input, textarea");
    if (!input || input.dataset.validatorWired === "true") return;
    input.dataset.validatorWired = "true";
    const run = () => fn(input);
    input.addEventListener("input", run);
    input.addEventListener("change", run);
    run();
  });
}

function removeGroupPane(name) {
  if (!name || name === "DEFAULT" || name === "GLOBAL" || name === "DNS") return;
  const pane = [...document.querySelectorAll(".group-pane")].find((item) => item.dataset.group === name);
  const btn = findGroupButton(name);
  if (!pane || !btn) return;
  pane.querySelectorAll("input[name], textarea[name], select[name]").forEach((el) => {
    if (Store.get(originalKey(el.name)) === null) {
      Store.set(originalKey(el.name), fieldValue(el));
      Store.set(originalPresentKey(el.name), serverHasEnv(el, false, fieldValue(el)) ? "1" : "0");
    }
    Store.set(envKey(el.name), "");
    trackRemovedEnv(el.name);
  });
  setGroupListValue(groupListValue().filter((item) => item !== name));
  pane.remove();
  btn.remove();
  const first = document.querySelector(".group-list button[data-group]");
  if (first) switchGroupPane(first.dataset.group);
  draftSaveDebounced();
}

function wireGroupRename(pane) {
  const input = pane.querySelector(".group-name-input");
  if (!input || input.dataset.wired === "true" || input.readOnly) return;
  input.dataset.wired = "true";
  input.addEventListener("change", () => {
    const oldName = pane.dataset.group;
    const newName = input.value.trim();
    if (!newName || newName === oldName) {
      input.value = oldName;
      return;
    }
    const oldPrefix = pane.dataset.prefix;
    const newPrefix = groupEnvPrefix(newName);
    pane.querySelectorAll("input[name], textarea[name], select[name]").forEach((el) => {
      if (!el.name || el.name === "GROUP" || el.name.indexOf(oldPrefix + "_") !== 0) return;
      const oldEnv = el.name;
      const newEnv = newPrefix + el.name.slice(oldPrefix.length);
      Store.set(envKey(oldEnv), "");
      trackRemovedEnv(oldEnv);
      if (Store.get(originalKey(newEnv)) === null) {
        Store.set(originalKey(newEnv), "");
        Store.set(originalPresentKey(newEnv), "0");
      }
      el.name = newEnv;
      const caption = el.closest("label")?.querySelector("em");
      if (caption) caption.textContent = newEnv;
      rememberField(el);
    });
    pane.dataset.group = newName;
    pane.dataset.prefix = newPrefix;
    input.dataset.original = newName;
    const state = input.closest(".field")?.querySelector("i");
    if (state) state.textContent = newPrefix;
    const btn = findGroupButton(oldName);
    if (btn) {
      btn.dataset.group = newName;
      btn.innerHTML = `<b>${escapeAttr(newName)}</b><small>${newPrefix}_*</small>`;
      btn.onclick = () => switchGroupPane(newName);
    }
    setGroupListValue(groupListValue().map((item) => item === oldName ? newName : item));
    switchGroupPane(newName);
  });
}

function initGroupEditor() {
  document.querySelectorAll(".group-pane").forEach(wireGroupRename);
  document.querySelectorAll(".group-pane").forEach(wireGroupPane);
  // Восстановление групп, существующих только в draft'е GROUP: сервер их
  // не рендерит до Применить, но в localStorage GROUP=... уже содержит имя,
  // плюс могут быть драфты <prefix>_USE/_PROXIES/... — без этого блока
  // новая группа исчезает из колонки при переходе на другую страницу и обратно.
  restoreDraftGroups();
  demoteOrPromoteRuleSetGroups();
  document.querySelectorAll('.group-pane[data-source="ruleset"] input[name], .group-pane[data-source="ruleset"] textarea[name], .group-pane[data-source="ruleset"] select[name]').forEach((el) => {
    el.addEventListener("input", demoteOrPromoteRuleSetGroups);
    el.addEventListener("change", demoteOrPromoteRuleSetGroups);
  });
  const first = document.querySelector(".group-list button[data-group]");
  if (first) switchGroupPane(first.dataset.group);
}

function restoreDraftGroups() {
  if (!document.getElementById("groupPanes")) return;
  const existing = new Set([...document.querySelectorAll(".group-pane")].map((p) => p.dataset.group));
  // groupListValue читает текущее значение input[name=GROUP] — wireFieldEvents
  // уже применил draft из localStorage к этому полю на момент initGroupEditor.
  groupListValue().forEach((name) => {
    if (!name || existing.has(name)) return;
    if (name === "DEFAULT" || name === "GLOBAL" || name === "DNS") return;
    addGroupPane(name);
  });
}

// Ссылки на готовые панели — тот же список, что в mihomo-remnasub-ros.
// Выбор пресета не отдельная env: он просто подставляет URL в EXTERNAL_UI_URL.
const EXTERNAL_UI_PRESETS = {
  "zashboard-cdn": "https://github.com/Zephyruso/zashboard/releases/latest/download/dist-cdn-fonts.zip",
  "zashboard": "https://github.com/Zephyruso/zashboard/releases/latest/download/dist.zip",
  "metacubexd": "https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip",
  "yacd-meta": "https://github.com/MetaCubeX/Yacd-meta/archive/refs/heads/gh-pages.zip"
};

function applyExternalUiPreset(select) {
  const url = EXTERNAL_UI_PRESETS[select.value];
  if (!url) return; // «Свой URL» — поле не трогаем
  const input = document.querySelector('input[name="EXTERNAL_UI_URL"]');
  if (!input) return;
  input.value = url;
  input.dispatchEvent(new Event("input", { bubbles: true }));
  input.dispatchEvent(new Event("change", { bubbles: true }));
}

// ---------- Панель mihomo ----------
// Панель живёт не на этой странице, а на RESTful-контроллере ядра: тот же
// хост, порт 9090, путь /ui/. Схему принудительно ставим http — контроллер
// TLS не слушает, даже если сюда пришли через https-реверс. Secret в HTML не
// печатается (страницы пре-рендерятся в статику и оседают в кеше браузера),
// он запрашивается через env-state по клику.
function mihomoPanelPreset(uiUrl) {
  const url = String(uiUrl || "").toLowerCase();
  if (url.includes("zashboard")) return "zashboard";
  if (url.includes("yacd")) return "yacd";
  if (url.includes("metacubexd")) return "metacubexd";
  return "";
}

function mihomoPanelUrl(secret, preset) {
  const panel = new URL(location.href);
  panel.protocol = "http:";
  panel.port = "9090";
  panel.pathname = "/ui/";
  panel.search = "";
  panel.hash = "";
  const q = new URLSearchParams({ hostname: location.hostname, port: "9090", http: "1" });
  if (secret) q.set("secret", secret);
  // Каждая панель читает параметры подключения по-своему: zashboard и
  // yacd-meta — из query string, metacubexd — из фрагмента. В README
  // metacubexd про это не сказано, но форма подключения предзаполняется
  // именно так — проверено на mihomo-remnasub-ros, откуда и взят разбор.
  // Секрет при этом попадает в историю браузера, иначе панель не
  // подключится сама.
  if (preset === "metacubexd") {
    panel.hash = "/?" + q.toString();
  } else if (preset === "zashboard") {
    q.set("label", "MihomoProxyRoS");
    panel.search = "?" + q.toString();
  } else if (preset === "yacd") {
    q.delete("http");
    q.set("hostname", "http://" + location.hostname);
    q.set("theme", "auto");
    q.set("title", "MihomoProxyRoS");
    panel.search = "?" + q.toString();
  }
  return panel.toString();
}

async function openMihomoPanel(btn) {
  const preset = mihomoPanelPreset(btn && btn.dataset ? btn.dataset.uiUrl : "");
  // Вкладку открываем синхронно, до await: после него браузер уже не считает
  // window.open реакцией на клик и режет вызов как попап. noopener здесь
  // передать нельзя — с ним window.open возвращает null, поэтому связь с
  // открытой вкладкой рвём вручную.
  const win = window.open("about:blank", "_blank");
  let secret = "";
  try {
    const values = await fetchSecretValues(["UI_SECRET"]);
    secret = values.UI_SECRET || "";
  } catch (e) {
    console.warn("UI_SECRET fetch failed:", e);
  }
  const url = mihomoPanelUrl(secret, preset);
  if (win) {
    win.opener = null;
    win.location.replace(url);
  } else {
    window.open(url, "_blank", "noopener");
  }
}

// ---------- Строки DPI: аргументы и имя прокси ----------
// В env лежит одно значение "<аргументы> #ИМЯ", в интерфейсе это два поля.
// Склеенное значение хранится в скрытом input с настоящим именем env, а
// разбор повторяет strategy_label из entrypoint.sh: метка — только последний
// сегмент после '#' без пробелов и служебных символов.
const STRATEGY_LABEL_BAD = /[\s=/\\,"#]/;
const STRATEGY_LABEL_BAD_G = /[\s=/\\,"#]/g;

function splitStrategyValue(value) {
  const raw = String(value || "");
  const pos = raw.lastIndexOf("#");
  if (pos < 0) return { cmd: raw, label: "" };
  const label = raw.slice(pos + 1);
  if (!label || STRATEGY_LABEL_BAD.test(label)) return { cmd: raw, label: "" };
  return { cmd: raw.slice(0, pos).replace(/\s+$/, ""), label };
}

function joinStrategyValue(cmd, label) {
  const args = String(cmd || "").trim();
  const name = String(label || "").replace(STRATEGY_LABEL_BAD_G, "");
  if (!name) return args;
  return args ? args + " #" + name : "#" + name;
}

function syncStrategyRow(row) {
  if (!row) return;
  const hidden = row.querySelector("input[data-dpi-value][name]");
  const cmd = row.querySelector(".dpi-cmd");
  if (!hidden || !cmd) return;
  const label = row.querySelector(".dpi-label");
  if (label) {
    const clean = label.value.replace(STRATEGY_LABEL_BAD_G, "");
    if (label.value !== clean) label.value = clean;
  }
  hidden.value = joinStrategyValue(cmd.value, label ? label.value : "");
  rememberField(hidden);
}

function initStrategyRow(row) {
  if (!row || row.dataset.strategyWired === "true") return;
  const hidden = row.querySelector("input[data-dpi-value][name]");
  const cmd = row.querySelector(".dpi-cmd");
  if (!hidden || !cmd) return;
  row.dataset.strategyWired = "true";
  const label = row.querySelector(".dpi-label");
  // Источник правды — скрытое поле: к этому моменту wireFieldEvents мог
  // подставить в него значение из черновика, и оно расходится с тем, что
  // отрисовал сервер. Видимые поля всегда пересобираются из него.
  const parts = splitStrategyValue(hidden.value);
  cmd.value = parts.cmd;
  if (label) label.value = parts.label;
  [cmd, label].forEach((input) => {
    if (input) input.addEventListener("input", () => syncStrategyRow(row));
  });
}

function initStrategyRows(root) {
  (root || document).querySelectorAll(".dpi-single-row, .dpi-packet-row").forEach(initStrategyRow);
}

// ---------- Списки серверов секции dns ----------
// Одна env на раздел, элементы через запятую. Видимые строки собираются
// обратно в скрытый input с именем env — так же, как headers у SUB_LINK.
function dnsEditorHidden(editor) {
  return editor.querySelector("input[name][data-dns-list-value]");
}

function syncDnsEditor(editor) {
  if (!editor) return;
  const hidden = dnsEditorHidden(editor);
  if (!hidden) return;
  const items = [];
  editor.querySelectorAll(".dns-list-item").forEach((input) => {
    const value = input.value.trim();
    if (value) items.push(value);
  });
  hidden.value = items.join(",");
  rememberField(hidden);
}

function wireDnsEditorRow(row) {
  const editor = row.closest(".dns-list-editor");
  row.querySelectorAll("input").forEach((input) => input.addEventListener("input", () => syncDnsEditor(editor)));
}

function dnsListRowHtml(editor, value) {
  const placeholder = escapeAttr(editor.dataset.placeholder || "");
  return `<input class="dns-list-item" value="${escapeAttr(value || "")}" placeholder="${placeholder}"><button type="button" onclick="removeDnsListRow(this)">Удалить</button>`;
}

function addDnsListRow(btn) {
  const editor = btn.closest(".dns-list-editor");
  if (!editor) return;
  const row = document.createElement("div");
  row.className = "dns-list-row";
  row.innerHTML = dnsListRowHtml(editor, "");
  editor.querySelector(".dns-list-rows").appendChild(row);
  wireDnsEditorRow(row);
  row.querySelector("input").focus();
  syncDnsEditor(editor);
}

function removeDnsListRow(btn) {
  const editor = btn.closest(".dns-list-editor");
  const row = btn.closest(".dns-list-row");
  if (row) row.remove();
  syncDnsEditor(editor);
}

// Строки всегда перерисовываются из скрытого input: к моменту вызова
// wireFieldEvents уже мог подставить туда значение из черновика, и оно
// отличается от того, что отрисовал сервер.
function renderDnsEditorRows(editor) {
  const hidden = dnsEditorHidden(editor);
  const rows = editor.querySelector(".dns-list-rows");
  if (!hidden || !rows) return;
  rows.innerHTML = "";
  String(hidden.value || "").split(",").map((item) => item.trim()).filter(Boolean).forEach((item) => {
    const row = document.createElement("div");
    row.className = "dns-list-row";
    row.innerHTML = dnsListRowHtml(editor, item);
    rows.appendChild(row);
  });
}

function initDnsListEditors(root) {
  (root || document).querySelectorAll(".dns-list-editor").forEach((editor) => {
    if (editor.dataset.wired === "true") return;
    editor.dataset.wired = "true";
    renderDnsEditorRows(editor);
    editor.querySelectorAll(".dns-list-row").forEach(wireDnsEditorRow);
  });
}

function addDnsPolicyRow(match, server, params) {
  const rows = document.getElementById("dnsPolicyRows");
  if (!rows) return;
  const div = document.createElement("div");
  div.className = "dns-policy-grid dns-policy-row";
  div.innerHTML = `
    <input class="dns-policy-match" value="${match || ""}" placeholder="+.example.com или rule-set:name">
    <input class="dns-policy-server" value="${server || ""}" placeholder="https://dns.quad9.net/dns-query">
    <input class="dns-policy-params" value="${params || ""}" placeholder="disable-ipv6=true&disable-qtype-65=true">
    <button type="button" onclick="removeDnsPolicyRow(this)">Удалить</button>
  `;
  rows.appendChild(div);
  div.querySelectorAll("input").forEach((input) => input.addEventListener("input", syncDnsPolicy));
  syncDnsPolicy();
}

function splitHeaderItem(raw) {
  const pos = String(raw || "").indexOf("=");
  if (pos < 0) return {key: raw || "", value: ""};
  return {key: raw.slice(0, pos), value: raw.slice(pos + 1)};
}

function addHeadersRow(editor, key, value) {
  const row = document.createElement("div");
  row.className = "headers-row";
  row.innerHTML = `<input class="headers-key" value="${escapeAttr(key)}" placeholder="Header"><input class="headers-value" value="${escapeAttr(value)}" placeholder="value"><button type="button">Удалить</button>`;
  editor.querySelector(".headers-rows").appendChild(row);
  row.querySelectorAll("input").forEach((input) => input.addEventListener("input", () => syncHeadersEditor(editor)));
  row.querySelector("button").addEventListener("click", () => {
    row.remove();
    syncHeadersEditor(editor);
  });
}

function syncHeadersEditor(editor) {
  const hidden = editor.querySelector("input.sub-link-headers-value");
  const items = [];
  editor.querySelectorAll(".headers-row").forEach((row) => {
    const key = row.querySelector(".headers-key").value.trim();
    const value = row.querySelector(".headers-value").value.trim();
    if (key) items.push(key + "=" + value);
  });
  hidden.value = items.join("#");
  rememberField(hidden);
}

function initHeadersEditors(root) {
  (root || document).querySelectorAll(".headers-editor").forEach((editor) => {
    if (editor.dataset.wired === "true") return;
    editor.dataset.wired = "true";
    const hidden = editor.querySelector("input.sub-link-headers-value");
    const current = hidden.value.trim();
    if (current) {
      current.split("#").forEach((item) => {
        const pair = splitHeaderItem(item);
        addHeadersRow(editor, pair.key, pair.value);
      });
    }
    editor.querySelector(".headers-add").addEventListener("click", () => addHeadersRow(editor, "", ""));
    if (!current) addHeadersRow(editor, "", "");
  });
}

function splitEndpointItem(raw) {
  const text = String(raw || "").trim();
  const pos = text.lastIndexOf(":");
  if (pos < 0) return {host: text, port: ""};
  return {host: text.slice(0, pos), port: text.slice(pos + 1)};
}

function addWgEndpointRow(editor, host, port) {
  const row = document.createElement("div");
  row.className = "wg-endpoint-row";
  row.innerHTML = `<input class="wg-host" value="${escapeAttr(host)}" placeholder="example.com"><input class="wg-port" value="${escapeAttr(port)}" placeholder="51820"><button type="button">Удалить</button>`;
  editor.querySelector(".wg-endpoint-rows").appendChild(row);
  row.querySelectorAll("input").forEach((input) => input.addEventListener("input", () => syncWgDst(editor)));
  row.querySelector("button").addEventListener("click", () => {
    row.remove();
    syncWgDst(editor);
  });
}

function syncWgDst(scope) {
  const editors = scope && scope.classList && scope.classList.contains("wg-endpoint-editor") ? [scope] : [...document.querySelectorAll(".wg-endpoint-editor")];
  editors.forEach((editor) => {
    const hidden = editor.querySelector('input[name="ZAPRET2_WG_DST"]');
    if (!hidden) return;
    const items = [...editor.querySelectorAll(".wg-endpoint-row")].map((row) => {
      const host = row.querySelector(".wg-host").value.trim();
      const port = row.querySelector(".wg-port").value.trim();
      if (!host || !port) return "";
      return host + ":" + port;
    }).filter(Boolean);
    hidden.value = items.join(",");
    rememberField(hidden);
  });
}

function initWgEndpointEditors(root) {
  (root || document).querySelectorAll(".wg-endpoint-editor").forEach((editor) => {
    if (editor.dataset.wired === "true") return;
    editor.dataset.wired = "true";
    const hidden = editor.querySelector('input[name="ZAPRET2_WG_DST"]');
    const rows = editor.querySelector(".wg-endpoint-rows");
    const current = hidden.value.trim();
    if (current) current.split(",").map(splitEndpointItem).forEach((item) => addWgEndpointRow(editor, item.host, item.port));
    if (!rows.children.length) addWgEndpointRow(editor, "", "");
    editor.querySelector(".wg-endpoint-add").addEventListener("click", () => {
      addWgEndpointRow(editor, "", "");
      syncWgDst(editor);
    });
    syncWgDst(editor);
  });
}

function previewEnvMap() {
  const map = new Map();
  const raw = document.getElementById("rulesPreviewEnv")?.value || "";
  raw.split(/\n/).forEach((line) => {
    const pos = line.indexOf("=");
    if (pos > 0) map.set(line.slice(0, pos), line.slice(pos + 1));
  });
  for (const key of Store.keys()) {
    if (key && key.startsWith("mihomo-env:")) map.set(key.slice("mihomo-env:".length), Store.get(key) || "");
  }
  document.querySelectorAll("#envForm input[name], #envForm textarea[name], #envForm select[name]").forEach((el) => map.set(el.name, fieldValue(el)));
  return map;
}

function splitList(value) {
  return String(value || "").split(/[,\s]+/).map((x) => x.trim()).filter(Boolean);
}

function remoteRuleSetFormat(value) {
  if (!/^https?:\/\//i.test(value)) return "";
  const path = value.split(/[?#]/, 1)[0].toLowerCase();
  if (path.endsWith(".mrs")) return "mrs";
  if (path.endsWith(".yaml") || path.endsWith(".yml")) return "yaml";
  return "";
}

function previewRuleSetSources(env) {
  const sources = [];
  [...env.keys()].filter((name) => /^RULE_SET[0-9]+_BASE64$/.test(name)).sort((a, b) => Number(a.match(/\d+/)[0]) - Number(b.match(/\d+/)[0])).forEach((key) => {
    const value = env.get(key) || "";
    const hash = value.indexOf("#");
    if (hash < 0) return;
    const name = value.slice(hash + 1).trim().replace(/[^a-zA-Z0-9_-]/g, "");
    if (name) sources.push({name, source: key});
  });
  (document.getElementById("rulesPreviewMounts")?.value || "").split(/\n/).map((x) => x.trim()).filter(Boolean).forEach((name) => sources.push({name, source: "mount"}));
  const seen = new Set();
  return sources.filter((item) => {
    if (seen.has(item.name)) return false;
    seen.add(item.name);
    return true;
  });
}

function buildPreviewRules() {
  const env = previewEnvMap();
  const rules = [{prio: -1, origin: "generated", detail: "fixed", rule: "RULE-SET,DNS_ruleset,DNS", editable: false}];
  [...env.keys()].filter((name) => /^RULES[0-9]+$/.test(name)).sort((a, b) => Number(a.slice(5)) - Number(b.slice(5))).forEach((name) => {
    const prio = Number(name.slice(5));
    const value = env.get(name) || "";
    const parts = value.split(";").map((x) => x.trim()).filter(Boolean);
    parts.forEach((rule) => rules.push({prio, origin: name, detail: "editable", rule, editable: true}));
  });
  const groupNames = splitList(env.get("GROUP"));
  let groupIdx = 0;
  groupNames.forEach((group) => {
    const prefix = groupEnvPrefix(group);
    const resources = ["GEOSITE", "GEOIP", "AS", "DOMAIN", "SUFFIX", "IPCIDR", "KEYWORD", "SRCIPCIDR", "DSCP"];
    const hasResource = resources.some((suffix) => (env.get(prefix + "_" + suffix) || "").trim() !== "");
    const hasUse = (env.get(prefix + "_USE") || "").trim() !== "";
    if (!hasResource && !hasUse) return;
    const prioRaw = (env.get(prefix + "_PRIORITY") || "").trim();
    const prio = prioRaw !== "" && Number.isFinite(Number(prioRaw)) ? Number(prioRaw) : 1000 + groupIdx;
    let geositeRemoteIndex = 0;
    splitList(env.get(prefix + "_GEOSITE")).forEach((item) => {
      const remoteFormat = remoteRuleSetFormat(item);
      if (/^https?:\/\//i.test(item) && !remoteFormat) return;
      const rs = remoteFormat ? `${group}_geosite_url_${++geositeRemoteIndex}` : `${group}_geosite_${item}`;
      rules.push({prio, origin: prefix + "_GEOSITE", detail: group, rule: `RULE-SET,${rs},${group}`});
    });
    let geoipRemoteIndex = 0;
    splitList(env.get(prefix + "_GEOIP")).forEach((item) => {
      const remoteFormat = remoteRuleSetFormat(item);
      if (/^https?:\/\//i.test(item) && !remoteFormat) return;
      const rs = remoteFormat ? `${group}_geoip_url_${++geoipRemoteIndex}` : `${group}_geoip_${item}`;
      const rule = !remoteFormat && item === "discord" ? `AND,((RULE-SET,${rs}),(NETWORK,UDP),(DST-PORT,19294-19344/50000-50100)),${group}` : `RULE-SET,${rs},${group}`;
      rules.push({prio, origin: prefix + "_GEOIP", detail: group, rule});
    });
    splitList(env.get(prefix + "_AS")).forEach((item) => {
      if (!/^AS/i.test(item)) return;
      rules.push({prio, origin: prefix + "_AS", detail: group, rule: `RULE-SET,${group}_as_${item},${group}`});
    });
    const custom = ["DOMAIN", "SUFFIX", "KEYWORD", "IPCIDR", "SRCIPCIDR"].some((suffix) => splitList(env.get(prefix + "_" + suffix)).length > 0);
    if (custom) rules.push({prio, origin: prefix + "_CUSTOM", detail: group, rule: `RULE-SET,${group}_custom_rules,${group}`});
    const dscp = (env.get(prefix + "_DSCP") || "").trim();
    if (dscp) {
      rules.push({prio, origin: prefix + "_DSCP", detail: group, rule: `DSCP,${dscp},${group}`});
      rules.push({prio, origin: prefix + "_DSCP", detail: group, rule: `IN-NAME,redir-in-dscp-${dscp},${group}`});
    }
    groupIdx += 1;
  });
  previewRuleSetSources(env).forEach((item, idx) => {
    const prefix = groupEnvPrefix(item.name);
    const prioRaw = (env.get(prefix + "_PRIORITY") || "").trim();
    const prio = prioRaw !== "" && Number.isFinite(Number(prioRaw)) ? Number(prioRaw) : 2000 + idx;
    rules.push({prio, origin: item.source, detail: item.name, rule: `RULE-SET,${item.name}_ruleset,${item.name}`});
  });
  rules.push({prio: 900000, origin: "generated", detail: "fixed", rule: "IN-NAME,redir-in,GLOBAL"});
  rules.push({prio: 900001, origin: "generated", detail: "fixed", rule: "IN-NAME,tun-in,GLOBAL"});
  rules.push({prio: 900002, origin: "generated", detail: "fixed", rule: "IN-NAME,mixed-in,GLOBAL"});
  rules.push({prio: 900003, origin: "generated", detail: "fixed", rule: "MATCH,DIRECT"});
  return rules.sort((a, b) => a.prio - b.prio);
}

// ===== Быстрое добавление сайта (обзор и страница «Правила и сайты») =====
// Запрос подписчика: вбить адрес, выбрать, через что его пускать, и нажать
// «Добавить». Всё остальное — имя группы, нужные env, порядок правил —
// панель подбирает сама и показывает заранее, до нажатия.

// Из ссылки достаём голое доменное имя: пользователь копирует адрес из
// браузера целиком, вместе со схемой, путём и параметрами.
function quickSiteDomain(raw) {
  let s = String(raw || "").trim();
  if (!s) return "";
  s = s.replace(/^[a-z0-9+.-]+:\/\//i, "");
  s = s.replace(/^[^@/]*@/, "");
  s = s.split(/[/?#]/)[0];
  s = s.replace(/:\d+$/, "");
  s = s.toLowerCase().replace(/\.+$/, "");
  // Кириллический домен (сайт.рф) mihomo понимает только в punycode —
  // браузер переводит его сам, стоит пропустить имя через URL.
  if (/[^\x00-\x7f]/.test(s)) {
    try { s = new URL("http://" + s).hostname; } catch (e) { return ""; }
  }
  // www. отбрасываем: DOMAIN-SUFFIX и так покрывает все поддомены.
  s = s.replace(/^www\./, "");
  if (!s.includes(".")) return "";
  if (!/^[a-z0-9.-]+$/.test(s)) return "";
  // Зона верхнего уровня всегда с буквами: «1.2.3» или IP доменом не считаем.
  if (!/[a-z]/.test(s.split(".").pop())) return "";
  return s;
}

// Имя для новой группы из домена: youtube.com → YOUTUBE, bbc.co.uk → BBC.
function quickSiteGroupName(domain, taken) {
  const src = String(domain || "");
  let base = (/^IP_/.test(src) ? src : src.split(".")[0]).toUpperCase().replace(/[^A-Z0-9_]/g, "");
  if (!base || /^[0-9]/.test(base)) base = "SITE" + (base || "");
  let name = base;
  let n = 2;
  while (taken.has(name)) name = base + n++;
  return name;
}

function quickSiteEnvMap() {
  return typeof previewEnvMap === "function" ? previewEnvMap() : new Map();
}

// Пишем черновик env так, чтобы его увидели и бейджи, и предпросмотр правил,
// и сборка команд: она обходит localStorage, поэтому страница, на которой
// поля нет, не мешает.
function quickSiteSetEnv(name, value) {
  const el = document.querySelector('#envForm [name="' + name + '"]');
  if (el) {
    el.value = value;
    el.dispatchEvent(new Event("input", { bubbles: true }));
    el.dispatchEvent(new Event("change", { bubbles: true }));
    return;
  }
  // Поля на странице нет (главная) — исходное значение берём из снимка env на
  // момент старта. Без этого панель считала переменную новой: GROUP уходил
  // командой envs/add, а не set, и затирал уже существующие группы.
  if (Store.get(originalKey(name)) === null) {
    const snap = serverEnvSnapshot();
    Store.set(originalKey(name), snap.has(name) ? snap.get(name) : "");
    Store.set(originalPresentKey(name), snap.has(name) ? "1" : "0");
  }
  Store.set(envKey(name), value);
}

// Только значения на момент старта, без черновика: #rulesPreviewEnv.
function serverEnvSnapshot() {
  const map = new Map();
  const raw = document.getElementById("rulesPreviewEnv")?.value || "";
  raw.split(/\n/).forEach((line) => {
    const pos = line.indexOf("=");
    if (pos > 0) map.set(line.slice(0, pos), line.slice(pos + 1));
  });
  return map;
}

function quickSiteTargets() {
  const map = quickSiteEnvMap();
  const groups = new Set(["GLOBAL"]);
  String(map.get("GROUP") || "").split(",").forEach((g) => {
    const t = g.trim();
    if (t) groups.add(t);
  });
  document.querySelectorAll('.group-pane[data-source="ruleset"]').forEach((p) => {
    if (p.dataset.group) groups.add(p.dataset.group);
  });
  const providers = typeof knownProviders === "function" ? [...knownProviders()].sort() : [];
  return { groups: [...groups].sort(), providers };
}

function quickSiteRender() {
  const box = document.getElementById("quickSiteTargets");
  if (!box) return;
  const t = quickSiteTargets();
  const chip = (kind, name, label) =>
    '<button type="button" class="chip" aria-pressed="false" data-kind="' + kind + '" data-name="' + escapeAttr(name) + '">' +
    escapeAttr(label || name) + "</button>";
  const rows = [
    ["Готовые группы", t.groups.map((g) => chip("group", g)).join(""), ""],
    ["Напрямую или запретить", chip("special", "DIRECT", "DIRECT — мимо прокси") + chip("special", "REJECT", "REJECT — заблокировать"), ""],
    ["Провайдер (создаст группу)", t.providers.map((p) => chip("provider", p)).join(""),
      "провайдеров пока нет — добавьте LINK, SUB_LINK или SOCKS"],
  ];
  const prev = box.querySelector(".chip.on");
  const prevKey = prev ? prev.dataset.kind + ":" + prev.dataset.name : "";
  box.innerHTML = rows.map(([title, chips, empty]) =>
    '<div class="chip-row"><span class="chip-row-title">' + title + "</span>" +
    (chips || '<span class="chip-empty">' + empty + "</span>") + "</div>").join("");
  if (prevKey) {
    const again = box.querySelector('.chip[data-kind="' + prevKey.split(":")[0] + '"][data-name="' + prevKey.split(":")[1] + '"]');
    if (again) {
      again.classList.add("on");
      again.setAttribute("aria-pressed", "true");
    }
  }
  quickSitePreview();
}

// Что именно ввёл человек: сайт или адрес. Сайт уходит в <ГРУППА>_SUFFIX
// (DOMAIN-SUFFIX), IPv4-адрес или подсеть — в <ГРУППА>_IPCIDR (IP-CIDR).
function quickSiteIPv4(raw) {
  let s = String(raw || "").trim().replace(/^[a-z0-9+.-]+:\/\//i, "");
  s = s.split(/[?#]/)[0];
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?::\d+)?(?:\/(\d{1,2}))?\/?$/.exec(s);
  if (!m) return "";
  const octets = m.slice(1, 5).map(Number);
  if (octets.some((o) => o > 255)) return "";
  const bits = m[5] === undefined ? 32 : Number(m[5]);
  if (bits < 0 || bits > 32) return "";
  return octets.join(".") + "/" + bits;
}

function quickSiteTarget(raw) {
  const ip = quickSiteIPv4(raw);
  if (ip) {
    const shown = ip.endsWith("/32") ? ip.slice(0, -3) : ip;
    const single = ip.endsWith("/32");
    return { value: ip, env: "IPCIDR", rule: "IP-CIDR," + ip, ruleTail: ",no-resolve",
      what: (single ? "адрес " : "подсеть ") + shown,
      subject: (single ? "Адрес " : "Подсеть ") + shown,
      go: "пойдёт", already: single ? "уже направлен" : "уже направлена",
      blocked: single ? "будет заблокирован" : "будет заблокирована",
      group: "IP_" + shown.replace(/[./]/g, "_") };
  }
  const domain = quickSiteDomain(raw);
  if (!domain) return null;
  // Домен в начале фразы с заглавной не пишем: это имя, а не слово.
  return { value: domain, env: "SUFFIX", rule: "DOMAIN-SUFFIX," + domain, ruleTail: "",
    what: domain, subject: domain + " и его поддомены",
    go: "пойдут", already: "уже направлены", blocked: "будут заблокированы", group: "" };
}

function quickSiteCurrent(map, prefix, target) {
  return String(map.get(prefix + "_" + target.env) || "").split(",").map((s) => s.trim()).filter(Boolean);
}

function quickSitePreview() {
  const out = document.getElementById("quickSitePreview");
  const btn = document.getElementById("quickSiteAdd");
  if (!out) return;
  const raw = document.getElementById("quickSiteUrl")?.value || "";
  const target = quickSiteTarget(raw);
  const chip = document.querySelector("#quickSiteTargets .chip.on");
  const disable = (msg, tone) => {
    out.textContent = msg;
    out.dataset.tone = tone || "";
    if (btn) btn.disabled = true;
  };
  if (!raw.trim()) return disable("Введите адрес сайта или IP — например https://youtube.com или 1.2.3.4.");
  if (!target) return disable("Не похоже ни на сайт, ни на IPv4: нужен домен вида youtube.com или адрес вида 1.2.3.4.", "warn");
  if (!chip) return disable("Выберите, куда направить " + target.what + ".");
  const kind = chip.dataset.kind;
  const name = chip.dataset.name;
  const map = quickSiteEnvMap();
  if (kind === "group") {
    const prefix = groupEnvPrefix(name);
    if (quickSiteCurrent(map, prefix, target).includes(target.value)) {
      return disable(target.subject + " " + target.already + " в группу " + name + ".", "warn");
    }
    out.textContent = target.subject + " " + target.go + " в группу " + name +
      " — добавится в " + prefix + "_" + target.env + ".";
  } else if (kind === "special") {
    out.textContent = target.subject + " " +
      (name === "DIRECT" ? target.go + " мимо прокси" : target.blocked) +
      " — добавится отдельным правилом " + quickSiteNextRules(map) + ".";
  } else {
    const taken = new Set(quickSiteTargets().groups);
    const g = quickSiteGroupName(target.group || target.value, taken);
    out.textContent = "Будет создана группа " + g + " на провайдере " + name + ", и " +
      target.subject.charAt(0).toLowerCase() + target.subject.slice(1) + " " + target.go +
      " в неё — это " + g + "_USE, " + g + "_" + target.env + " и запись в GROUP.";
  }
  out.dataset.tone = "";
  if (btn) btn.disabled = false;
}

function quickSiteNextRules(map) {
  let idx = 1;
  const used = new Set();
  (map || quickSiteEnvMap()).forEach((_v, k) => {
    const m = /^RULES(\d+)$/.exec(k);
    if (m) used.add(Number(m[1]));
  });
  document.querySelectorAll('#rules [data-index]').forEach((row) => used.add(Number(row.dataset.index)));
  while (used.has(idx)) idx++;
  return "RULES" + idx;
}

function quickSiteAddRulesRow(value) {
  const wrap = document.getElementById("rules");
  if (!wrap || typeof addRow !== "function") {
    const name = quickSiteNextRules();
    quickSiteSetEnv(name, value);
    return name;
  }
  const before = new Set([...wrap.querySelectorAll("[data-index]")].map((r) => r.dataset.index));
  addRow("rules", "RULES", true);
  const row = [...wrap.querySelectorAll("[data-index]")].find((r) => !before.has(r.dataset.index));
  const input = row?.querySelector("input[name]");
  if (!input) return "";
  input.value = value;
  input.dispatchEvent(new Event("input", { bubbles: true }));
  input.dispatchEvent(new Event("change", { bubbles: true }));
  return input.name;
}

// «Недавно добавленные» через карточку. Лог лежит в /dev/shm на сервере
// (/cgi-bin/panel-data?name=recent): виден с любого устройства, сбрасывается
// рестартом контейнера, флешку не трогает. Кнопка «Удалить» сверяется с
// актуальными env, а не с логом: что уже убрали, удалять не предлагается.
const QuickRecent = {
  items: [],
  loaded: false,
  async load() {
    if (this.loaded) return;
    this.loaded = true;
    try {
      const data = await (await fetch("/cgi-bin/panel-data?name=recent", { cache: "no-store" })).json();
      if (Array.isArray(data)) this.items = data.slice(-50);
    } catch (e) { /* пусто */ }
  },
  save() {
    fetch("/cgi-bin/panel-data?name=recent", {
      method: "POST", headers: { "Content-Type": "application/json", "X-Requested-With": "mihomo-ui" },
      body: JSON.stringify(this.items.slice(-50)),
    }).catch(() => {});
  },
  add(entry) {
    this.items = this.items.filter((it) => !(it.value === entry.value && it.env === entry.env));
    this.items.push(Object.assign({ at: Date.now() }, entry));
    this.items = this.items.slice(-50);
    this.save();
  },
  drop(entry) {
    this.items = this.items.filter((it) => it !== entry);
    this.save();
  },
};

function quickRecentPresent(entry, env) {
  if (entry.kind === "special") return String(env.get(entry.env) || "") === entry.rule;
  return splitList(env.get(entry.env)).includes(entry.value);
}

function quickRecentRender() {
  const box = document.getElementById("quickSiteRecent");
  if (!box) return;
  const env = quickSiteEnvMap();
  const items = QuickRecent.items.slice().reverse();
  box.hidden = !items.length;
  if (!items.length) { box.innerHTML = ""; return; }
  const time = (ms) => { const d = new Date(ms); return d.toLocaleString([], { day: "2-digit", month: "2-digit", hour: "2-digit", minute: "2-digit" }); };
  box.innerHTML = "<b>Недавно добавленные</b><ul>" + items.map((it, i) => {
    const present = quickRecentPresent(it, env);
    return '<li data-i="' + i + '"><code>' + escapeAttr(it.value) + "</code> → " + escapeAttr(it.target) +
      ' <span class="quick-site-recent-env">' + escapeAttr(it.env) + " · " + time(it.at) + "</span> " +
      (present ? '<button type="button" class="ghost quick-site-recent-del">Удалить</button>'
               : '<span class="quick-site-recent-gone">нет в env</span> <button type="button" class="ghost quick-site-recent-forget" title="Убрать из списка">✕</button>') +
      "</li>";
  }).join("") + "</ul>";
}

function quickRecentDelete(entry) {
  const env = quickSiteEnvMap();
  if (!quickRecentPresent(entry, env)) { quickRecentRender(); return; }
  if (entry.kind === "special") {
    quickSiteSetEnv(entry.env, "");
  } else {
    const rest = splitList(env.get(entry.env)).filter((v) => v !== entry.value);
    quickSiteSetEnv(entry.env, rest.join(","));
    // Группа, которую создала сама карточка и в которой ничего не осталось,
    // уходит целиком: из GROUP и вместе с её _USE.
    if (entry.created && !rest.length) {
      const prefix = groupEnvPrefix(entry.target);
      const others = ["_SUFFIX", "_DOMAIN", "_IPCIDR"].filter((s) => prefix + s !== entry.env && splitList(env.get(prefix + s)).length);
      if (!others.length) {
        const groups = String(env.get("GROUP") || "").split(",").map((s) => s.trim()).filter((g) => g && g !== entry.target);
        quickSiteSetEnv("GROUP", groups.join(","));
        quickSiteSetEnv(prefix + "_USE", "");
      }
    }
  }
  QuickRecent.drop(entry);
  quickSiteRender();
  quickRecentRender();
  if (typeof renderRulesPreview === "function") renderRulesPreview();
  if (typeof refreshAllBadges === "function") refreshAllBadges();
}

function quickSiteAdd() {
  const input = document.getElementById("quickSiteUrl");
  const done = document.getElementById("quickSiteDone");
  const target = quickSiteTarget(input?.value || "");
  const chip = document.querySelector("#quickSiteTargets .chip.on");
  if (!target || !chip) return;
  const kind = chip.dataset.kind;
  const name = chip.dataset.name;
  const map = quickSiteEnvMap();
  let note = "";
  if (kind === "group") {
    const prefix = groupEnvPrefix(name);
    const cur = quickSiteCurrent(map, prefix, target);
    if (cur.includes(target.value)) return;
    cur.push(target.value);
    quickSiteSetEnv(prefix + "_" + target.env, cur.join(","));
    QuickRecent.add({ kind: "group", value: target.value, env: prefix + "_" + target.env, target: name });
    note = target.value + " → группа " + name + " (" + prefix + "_" + target.env + ")";
  } else if (kind === "special") {
    const rule = target.rule + "," + name + target.ruleTail;
    const rulesName = quickSiteAddRulesRow(rule);
    if (rulesName) QuickRecent.add({ kind: "special", value: target.value, env: rulesName, target: name, rule });
    note = target.value + " → " + name;
  } else {
    const taken = new Set(quickSiteTargets().groups);
    const g = quickSiteGroupName(target.group || target.value, taken);
    const groups = String(map.get("GROUP") || "").split(",").map((s) => s.trim()).filter(Boolean);
    if (!groups.includes(g)) groups.push(g);
    quickSiteSetEnv("GROUP", groups.join(","));
    quickSiteSetEnv(g + "_USE", name);
    quickSiteSetEnv(g + "_" + target.env, target.value);
    QuickRecent.add({ kind: "provider", value: target.value, env: g + "_" + target.env, target: g, created: true });
    note = target.value + " → новая группа " + g + " на провайдере " + name;
  }
  if (input) input.value = "";
  if (done) {
    const line = document.createElement("div");
    line.textContent = "Добавлено: " + note;
    done.appendChild(line);
  }
  quickSiteRender();
  quickRecentRender();
  if (typeof renderRulesPreview === "function") renderRulesPreview();
  if (typeof refreshAllBadges === "function") refreshAllBadges();
}

function quickSiteInit() {
  const box = document.getElementById("quickSiteTargets");
  if (!box) return;
  // Повторная инициализация не должна вешать второй обработчик: два
  // переключателя на одном клике гасят друг друга, и выбор цели перестаёт
  // работать вообще. Перерисовать список при этом полезно.
  if (box.dataset.quickSiteWired === "true") {
    quickSiteRender();
    return;
  }
  box.dataset.quickSiteWired = "true";
  quickSiteRender();
  quickSiteRosInit();
  box.addEventListener("click", (e) => {
    const chip = e.target.closest(".chip");
    if (!chip) return;
    const on = chip.classList.contains("on");
    box.querySelectorAll(".chip").forEach((c) => {
      c.classList.remove("on");
      c.setAttribute("aria-pressed", "false");
    });
    if (!on) {
      chip.classList.add("on");
      chip.setAttribute("aria-pressed", "true");
    }
    quickSitePreview();
  });
  // Не onclick="quickSiteAdd()": на странице правил карточка лежит внутри
  // #envForm, а inline-обработчик ищет имена и в форме, где quickSiteAdd — это
  // сама кнопка по id. Вызов падал с TypeError, и кнопка молчала.
  document.getElementById("quickSiteAdd")?.addEventListener("click", quickSiteAdd);
  const url = document.getElementById("quickSiteUrl");
  if (url) {
    url.addEventListener("input", quickSitePreview);
    url.addEventListener("keydown", (e) => {
      if (e.key !== "Enter") return;
      e.preventDefault();
      const btn = document.getElementById("quickSiteAdd");
      if (btn && !btn.disabled) quickSiteAdd();
    });
  }
  quickSitePreview();
}

function renderRulesPreview() {
  const wrap = document.getElementById("finalRulesPreview");
  if (!wrap) return;
  wrap.innerHTML = "";
  buildPreviewRules().forEach((item, index) => {
    const row = document.createElement("div");
    // Итоговый порядок — это справка, а не форма: строка текста вместо двух
    // полей ввода только для чтения. Раньше каждое правило занимало карточку
    // в сотню пикселей, и три десятка правил растягивались на несколько экранов.
    row.className = item.editable ? "final-rule-row editable-rule-row" : "final-rule-row readonly-rule-row";
    const detail = item.detail && item.detail !== item.origin ? " · " + item.detail : "";
    row.innerHTML =
      `<span class="rule-num">${index + 1}</span>` +
      `<code class="rule-text" title="${escapeAttr(item.rule)}">${escapeAttr(item.rule)}</code>` +
      `<span class="rule-origin" title="priority: ${escapeAttr(item.prio)}">${escapeAttr(item.origin)}${escapeAttr(detail)}</span>`;
    wrap.appendChild(row);
  });
}

function addPreviewRule() {
  addRow("rules", "RULES", true);
}

function removeDnsPolicyRow(btn) {
  const row = btn.closest(".dns-policy-row");
  if (row) row.remove();
  syncDnsPolicy();
}

function syncDnsPolicy() {
  const hidden = document.getElementById("nameserverPolicyValue");
  const rows = document.querySelectorAll(".dns-policy-row");
  if (!hidden) return;
  const items = [];
  rows.forEach((row) => {
    const match = row.querySelector(".dns-policy-match")?.value.trim() || "";
    const server = row.querySelector(".dns-policy-server")?.value.trim() || "";
    const params = row.querySelector(".dns-policy-params")?.value.trim() || "";
    if (!match || !server) return;
    items.push(match + "#" + server + (params ? "#" + params : ""));
  });
  hidden.value = items.join(",");
  rememberField(hidden);
}

function trackRemovedEnv(name) {
  if (!name) return;
  const form = document.getElementById("envForm");
  if (!form || [...form.querySelectorAll("input[data-removed-env]")].some((el) => el.dataset.removedEnv === name)) return;
  const hidden = document.createElement("input");
  hidden.type = "hidden";
  hidden.name = name;
  hidden.value = "";
  hidden.dataset.removedEnv = name;
  form.appendChild(hidden);
}

function removeEnvRow(btn) {
  const row = btn.closest(".env-row");
  if (!row) return;
  row.querySelectorAll("input[name], textarea[name], select[name]").forEach((el) => {
    const wasOnServer = originalWasPresent(el.name);
    if (wasOnServer) {
      Store.set(envKey(el.name), "");
      trackRemovedEnv(el.name);
    } else {
      // Pure draft — purge from localStorage instead of leaving an empty
      // record that would later look "modified to empty" or trigger a
      // spurious /container/envs/remove.
      Store.remove(envKey(el.name));
      Store.remove(originalKey(el.name));
      Store.remove(originalPresentKey(el.name));
      Store.remove(pageKey(el.name));
    }
  });
  row.remove();
  if (document.getElementById("finalRulesPreview")) renderRulesPreview();
  // Badges + pending-removals panel need an explicit refresh: removing a row
  // doesn't trigger any input/change event that the form's bubble listener
  // would catch, so without this call the modified-count chip and the
  // "будут удалены" banner stay stale until the user touches another field
  // or navigates away and back.
  if (typeof refreshAllBadges === "function") refreshAllBadges();
  // Аналогично draftSaveDebounced — программное удаление не триггерит
  // input/change, без этого сервер-side draft не узнает о удалении и
  // следующий browser-restart с очищенной localStorage воскресит строку.
  draftSaveDebounced();
}

function switchYaml(name) {
  document.querySelectorAll(".yaml-file").forEach((el) => {
    el.hidden = el.dataset.name !== name;
    el.classList.toggle("active", el.dataset.name === name);
  });
  document.querySelectorAll(".file-list button").forEach((el) => el.classList.toggle("active", el.dataset.name === name));
  if (name && location.hash.slice(1) !== encodeURIComponent(name)) {
    history.replaceState(null, "", "#" + encodeURIComponent(name));
  }
}

let activeYamlPre = null;

function copyActiveYaml(btn) {
  const active = document.querySelector(".yaml-file.active pre");
  if (!active) return;
  const text = active.textContent || "";
  const finish = () => {
    if (!btn) return;
    const oldText = btn.textContent;
    btn.textContent = "Скопировано";
    btn.classList.add("copied");
    setTimeout(() => {
      btn.textContent = oldText;
      btn.classList.remove("copied");
    }, 1800);
  };
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).then(finish).catch(() => {
      const area = document.createElement("textarea");
      area.value = text;
      area.style.cssText = "position:fixed;left:-9999px";
      document.body.appendChild(area);
      area.focus();
      area.select();
      document.execCommand("copy");
      document.body.removeChild(area);
      finish();
    });
  } else {
    const area = document.createElement("textarea");
    area.value = text;
    area.style.cssText = "position:fixed;left:-9999px";
    document.body.appendChild(area);
    area.focus();
    area.select();
    document.execCommand("copy");
    document.body.removeChild(area);
    finish();
  }
}

function selectPreText(pre) {
  const range = document.createRange();
  range.selectNodeContents(pre);
  const selection = window.getSelection();
  selection.removeAllRanges();
  selection.addRange(range);
}

document.addEventListener("keydown", (event) => {
  if (!(event.ctrlKey || event.metaKey) || event.key.toLowerCase() !== "a") return;
  const targetPre = event.target && event.target.closest ? event.target.closest(".yaml-file.active pre") : null;
  const pre = targetPre || activeYamlPre;
  if (!pre || !pre.closest(".yaml-file.active")) return;
  event.preventDefault();
  selectPreText(pre);
});

document.addEventListener("pointerdown", (event) => {
  const pre = event.target && event.target.closest ? event.target.closest(".yaml-file.active pre") : null;
  if (pre) activeYamlPre = pre;
});

// ===== SOCKS5 provider editor (Providers → SOCKS* tab) =====
// Each SOCKS<N>= env is a single '#'-separated key=value string. The visible
// editor breaks it into named sub-fields; on every input we rebuild the
// hidden ENV value.

function socksRowReadSubfields(row) {
  const get = (sel) => row.querySelector(sel);
  const trim = (v) => (v == null ? "" : String(v).trim());
  return {
    server:   trim(get(".socks-server")?.value),
    port:     trim(get(".socks-port")?.value),
    username: trim(get(".socks-username")?.value),
    password: trim(get(".socks-password")?.value),
    fingerprint: trim(get(".socks-fingerprint")?.value),
    "ip-version": trim(get(".socks-ip-version")?.value),
    tls: get(".socks-tls")?.checked ? "true" : "",
    "skip-cert-verify": get(".socks-skip-cert-verify")?.checked ? "true" : "",
    // udp defaults to true in entrypoint, so we emit explicit false only.
    udp: get(".socks-udp")?.checked ? "" : "false",
  };
}

function syncSocksRow(row) {
  if (!row) return;
  const hidden = row.querySelector('input[type="hidden"]');
  if (!hidden) return;
  const vals = socksRowReadSubfields(row);
  // Keep deterministic order matching entrypoint expectations:
  const order = ["server", "port", "username", "password", "tls", "fingerprint", "skip-cert-verify", "udp", "ip-version"];
  const parts = [];
  order.forEach((k) => {
    const v = vals[k];
    if (v !== "" && v !== undefined && v !== null) parts.push(k + "=" + v);
  });
  hidden.value = parts.join("#");
  // Bubble to localStorage / draft system + badges.
  rememberField(hidden);
  refreshAllBadges();
}

function wireSocksRow(row) {
  initPasswordToggles(row);
  row.querySelectorAll("input, select").forEach((el) => {
    if (el.type === "hidden") return;
    el.addEventListener("input",  () => syncSocksRow(row));
    el.addEventListener("change", () => syncSocksRow(row));
  });
}

function socksTitleEl(row) {
  return row.querySelector(".socks-title");
}

function addSocksRow() {
  const wrap = document.getElementById("socksRows");
  if (!wrap) return;
  const usedIdx = new Set();
  wrap.querySelectorAll(".socks-row").forEach((r) => {
    const i = parseInt(r.dataset.index || "-1", 10);
    if (!isNaN(i)) usedIdx.add(i);
  });
  let idx = 0;
  while (usedIdx.has(idx)) idx += 1;
  const name = "SOCKS" + idx;
  const div = document.createElement("div");
  div.className = "env-row socks-row";
  div.dataset.index = String(idx);
  div.dataset.maxIndex = "99";
  div.innerHTML = `
    <input type="hidden" name="${name}" value="" data-default="" data-base="SOCKS">
    <div class="socks-content">
      <b class="socks-title">${name}</b>
      <div class="socks-grid">
        <label><span>server *</span><input class="socks-server" placeholder="1.2.3.4 / host"></label>
        <label><span>port *</span><input class="socks-port" type="number" placeholder="1080"></label>
        <label><span>username</span><input class="socks-username"></label>
        <label><span>password</span><input class="socks-password"></label>
        <label><span>fingerprint</span><input class="socks-fingerprint" placeholder="chrome / firefox / …"></label>
        <label><span>ip-version</span>
          <select class="socks-ip-version">
            <option value="" selected>— (default ipv4) —</option>
            <option value="ipv4">ipv4</option>
            <option value="ipv6">ipv6</option>
            <option value="dual">dual</option>
            <option value="ipv4-prefer">ipv4-prefer</option>
            <option value="ipv6-prefer">ipv6-prefer</option>
          </select>
        </label>
      </div>
      <div class="socks-toggles">
        <label class="socks-toggle"><input type="checkbox" class="socks-tls"><span>tls</span></label>
        <label class="socks-toggle"><input type="checkbox" class="socks-skip-cert-verify"><span>skip-cert-verify</span></label>
        <label class="socks-toggle"><input type="checkbox" class="socks-udp" checked><span>udp</span></label>
      </div>
    </div>
    <button type="button" onclick="removeSocksRow(this)">Удалить</button>
  `;
  wrap.appendChild(div);
  // New SOCKS row is a draft, not from server.
  div.querySelectorAll("input[name], textarea[name], select[name]").forEach((el) => {
    el.dataset.fromDraft = "true";
  });
  // Re-use existing indexed-row machinery (grip + index input + drag).
  if (typeof ensureIndexedRowControls === "function") ensureIndexedRowControls(div);
  if (typeof initDragAndDrop === "function") initDragAndDrop(wrap);
  wireSocksRow(div);
  syncSocksRow(div);
  sortIndexedRows(wrap);
  if (typeof refreshAllBadges === "function") refreshAllBadges();
}

function removeSocksRow(btn) {
  const row = btn.closest(".socks-row");
  if (!row) return;
  const hidden = row.querySelector('input[type="hidden"]');
  if (hidden && hidden.name) {
    try { Store.set(envKey(hidden.name), ""); } catch (e) {}
  }
  row.remove();
  refreshAllBadges();
}

function initSocksEditor() {
  const wrap = document.getElementById("socksRows");
  if (!wrap) return;
  wrap.querySelectorAll(".socks-row").forEach((row) => wireSocksRow(row));
  // Keep title <b> in sync with the index input from indexed-row machinery.
  wrap.addEventListener("input", (e) => {
    if (!e.target.matches(".env-index input")) return;
    const row = e.target.closest(".socks-row");
    if (!row) return;
    const hidden = row.querySelector('input[type="hidden"]');
    const title = socksTitleEl(row);
    if (hidden && title) title.textContent = hidden.name;
  });
}

// ===== Validation for *_USE and *_PROXIES inputs (proxy groups page) =====

function readKnownProvidersSeed() {
  const el = document.getElementById("known-providers-seed");
  if (!el) return { awg: [], mounted: [] };
  try { return JSON.parse(el.textContent || "{}"); }
  catch (e) { return { awg: [], mounted: [] }; }
}

function knownProviders() {
  const set = new Set();
  const seed = readKnownProvidersSeed();
  (seed.awg || []).forEach((n) => set.add(n));
  (seed.mounted || []).forEach((n) => set.add(n));
  // `envs` is the server-emitted snapshot of LINK*/SUB_LINK*/SOCKS*/DPI names
  // (see groups_page in cgi-bin/index.sh). Without it the validator could only
  // see ENV names that already had localStorage drafts — i.e. ones the user
  // had visited at least once.
  (seed.envs || []).forEach((n) => set.add(n));
  // Провайдеры из файлов: сервер напечатал их на момент старта. Как только
  // живой список пришёл, верим диску — удалённый файл перестаёт быть
  // «известным» (и use на него подсветится), новый сразу доступен в составе.
  ["awg", "proxy"].forEach((type) => {
    if (typeof LiveFiles === "undefined" || !LiveFiles.current[type]) return;
    startupProviderNames(type).forEach((n) => set.delete(n));
    fileProviderNames(type).forEach((n) => set.add(n));
  });
  // Dynamic providers derived from currently-set ENVs (LINK/SUB_LINK/SOCKS
  // and DPI variants). Read from localStorage so this works cross-page.
  for (const key of Store.keys()) {
    if (!key || !key.startsWith("mihomo-env:")) continue;
    const name = key.slice("mihomo-env:".length);
    const val = (Store.get(key) || "").trim();
    if (!val) continue;
    let m;
    if (/^LINK\d*$/.test(name) || /^SUB_LINK\d+$/.test(name) || /^SOCKS\d+$/.test(name)) {
      set.add(name);
    } else if ((m = name.match(/^BYEDPI_CMD(\d*)$/))) {
      set.add(m[1] ? "BYEDPI_" + m[1] : "BYEDPI");
    } else if ((m = name.match(/^ZAPRET_CMD(\d*)$/))) {
      set.add(m[1] ? "ZAPRET_" + m[1] : "ZAPRET");
    } else if ((m = name.match(/^ZAPRET2_CMD(\d*)$/))) {
      set.add(m[1] ? "ZAPRET2_" + m[1] : "ZAPRET2");
    }
  }
  return set;
}

function knownGroups() {
  // Group names case-sensitive: validator matches exactly what user typed
  // in GROUP env. Hard-coded system groups are uppercase by entrypoint
  // contract — they're always referenced as DEFAULT/GLOBAL/DNS.
  const set = new Set(["DEFAULT", "GLOBAL", "DNS"]);
  const env = Store.get("mihomo-env:GROUP") || "";
  env.split(",").forEach((g) => {
    const t = g.trim();
    if (t) set.add(t);
  });
  document.querySelectorAll('.group-pane[data-source="ruleset"]').forEach((p) => {
    if (p.dataset.group) set.add(p.dataset.group);
  });
  return set;
}

const PROXIES_SPECIALS = new Set(["DIRECT", "REJECT", "REJECT-DROP", "PASS"]);

// exclude-type у групп: Adapter Type из mihomo/constant/adapters.go.
// Сравнение регистронезависимое — храним lower-case.
// https://github.com/MetaCubeX/mihomo/blob/Alpha/constant/adapters.go
const EXCLUDE_TYPE_VALUES = new Set([
  "direct", "reject", "rejectdrop", "compatible", "pass", "passrule", "rematch", "dns",
  "relay", "selector", "fallback", "urltest", "loadbalance",
  "shadowsocks", "shadowsocksr", "snell", "socks5", "http",
  "vmess", "vless", "trojan", "hysteria", "hysteria2",
  "wireguard", "tuic", "ssh", "mieru", "anytls", "sudoku", "masque",
  "trusttunnel", "naive", "shadowquic", "openvpn", "tailscale",
  "zerotier", "easytier", "gostrelay",
]);

// exclude-type у подписок ядро сверяет с полем type узла, а не с Adapter Type:
// ss, ssr и gost-relay вместо Shadowsocks, ShadowsocksR и GostRelay.
// https://github.com/MetaCubeX/mihomo/blob/Alpha/adapter/parser.go
const PROVIDER_EXCLUDE_TYPE_VALUES = new Set([
  "ss", "ssr", "socks5", "http", "vmess", "vless", "snell", "trojan",
  "hysteria", "hysteria2", "wireguard", "tuic", "shadowquic", "gost-relay",
  "direct", "dns", "reject", "rematch", "ssh", "mieru", "anytls", "sudoku",
  "masque", "trusttunnel", "naive", "openvpn", "tailscale", "zerotier",
  "easytier",
]);

function invalidKey(name) { return "mihomo-invalid:" + name; }

function setFieldValidity(box, kind, message) {
  box.classList.remove("field-invalid", "field-warn");
  const input = box.querySelector("input, textarea");
  const name = input && input.name;
  if (kind === "ok") {
    box.removeAttribute("data-tooltip");
    if (input) input.removeAttribute("aria-invalid");
    if (name) {
      try { Store.remove(invalidKey(name)); } catch (e) {}
    }
    return;
  }
  box.setAttribute("data-tooltip", message || "");
  box.classList.add(kind === "warn" ? "field-warn" : "field-invalid");
  if (input) input.setAttribute("aria-invalid", kind === "invalid" ? "true" : "false");
  // Persist invalid status so other pages can count it in the nav badge.
  // 'warn' is informational only and does not count toward the error badge.
  if (name) {
    try {
      if (kind === "invalid") {
        Store.set(invalidKey(name), "1");
        // Ensure we know what page this field belongs to (validators may
        // run before the field has ever been modified, so pageKey may be unset).
        if (!Store.get(pageKey(name))) {
          Store.set(pageKey(name), location.pathname);
        }
      } else {
        Store.remove(invalidKey(name));
      }
    } catch (e) {}
  }
}

// Returns { items, syntaxError } parsing a comma-separated list.
// syntaxError fires on trailing comma, double comma, or leading/trailing
// whitespace inside an element (e.g. "LINK1 ,LINK2" / " LINK1").
function parseCsvField(raw) {
  if (!raw) return { items: [], syntaxError: null };
  // Strict: no leading/trailing whitespace in the raw value either.
  if (/^\s|\s$/.test(raw)) {
    return { items: [], syntaxError: "лишние пробелы по краям значения" };
  }
  const parts = raw.split(",");
  for (let i = 0; i < parts.length; i++) {
    if (parts[i] === "") {
      return { items: [], syntaxError: i === parts.length - 1
        ? "висячая запятая в конце"
        : "пустой элемент между запятыми" };
    }
    if (/^\s|\s$/.test(parts[i])) {
      return { items: [], syntaxError: 'лишний пробел вокруг "' + parts[i].trim() + '"' };
    }
  }
  return { items: parts, syntaxError: null };
}

function validateUseInput(input) {
  const box = input.closest(".field-validated");
  if (!box) return;
  const raw = input.value || "";
  if (!raw) { setFieldValidity(box, "ok"); return; }
  if (raw === "none") { setFieldValidity(box, "ok"); return; }
  const parsed = parseCsvField(raw);
  if (parsed.syntaxError) { setFieldValidity(box, "invalid", "Синтаксис: " + parsed.syntaxError); return; }
  const providers = knownProviders();
  const unknown = parsed.items.filter((it) => !providers.has(it));
  if (unknown.length) {
    setFieldValidity(box, "invalid", "Не найдены провайдеры (регистрозависимо): " + unknown.join(", "));
  } else {
    setFieldValidity(box, "ok");
  }
}

function validateProxiesInput(input) {
  const box = input.closest(".field-validated");
  if (!box) return;
  const raw = input.value || "";
  if (!raw) { setFieldValidity(box, "ok"); return; }
  const parsed = parseCsvField(raw);
  if (parsed.syntaxError) { setFieldValidity(box, "invalid", "Синтаксис: " + parsed.syntaxError); return; }
  const groups = knownGroups();
  const unknown = parsed.items.filter((it) => {
    if (PROXIES_SPECIALS.has(it)) return false;     // strict-case specials
    if (groups.has(it)) return false;               // strict-case group name
    return true;
  });
  if (unknown.length) {
    setFieldValidity(box, "invalid", "Допустимы только имена прокси-групп (регистрозависимо) и DIRECT/REJECT/REJECT-DROP/PASS. Неизвестно: " + unknown.join(", "));
  } else {
    setFieldValidity(box, "ok");
  }
}

// exclude-type использует `|` как разделитель (см. mihomo wiki).
// Регистр не важен. Набор имён у групп и подписок (SUB_LINK*) разный.
function validateExcludeTypeInput(input) {
  const box = input.closest(".field-validated");
  if (!box) return;
  const raw = input.value || "";
  if (!raw) { setFieldValidity(box, "ok"); return; }
  if (/^\s|\s$/.test(raw)) {
    setFieldValidity(box, "invalid", "Синтаксис: лишние пробелы по краям значения");
    return;
  }
  const parts = raw.split("|");
  for (let i = 0; i < parts.length; i++) {
    if (parts[i] === "") {
      setFieldValidity(box, "invalid", "Синтаксис: " + (i === parts.length - 1
        ? 'висячий "|" в конце'
        : 'пустой элемент между "|"'));
      return;
    }
    if (/^\s|\s$/.test(parts[i])) {
      setFieldValidity(box, "invalid", 'Синтаксис: лишний пробел вокруг "' + parts[i].trim() + '"');
      return;
    }
  }
  const isProvider = /^SUB_LINK/.test(input.name || "");
  const known = isProvider ? PROVIDER_EXCLUDE_TYPE_VALUES : EXCLUDE_TYPE_VALUES;
  const unknown = parts.filter((it) => !known.has(it.toLowerCase()));
  if (unknown.length) {
    setFieldValidity(box, "invalid", (isProvider
      ? "Не type узла из YAML (ss, vless, …): "
      : "Не Adapter Type (регистр не важен): ") + unknown.join(", "));
  } else {
    setFieldValidity(box, "ok");
  }
}

// Одно имя прокси-группы / служебка (DIRECT/REJECT/...). Используется
// для *_DIALER_PROXY (SUB_LINK*, LINK*) — там mihomo принимает один токен,
// CSV невалидно. Допустимый набор совпадает с _PROXIES (групп + спецы).
function validateProxyNameInput(input) {
  const box = input.closest(".field-validated");
  if (!box) return;
  const raw = input.value || "";
  if (!raw) { setFieldValidity(box, "ok"); return; }
  if (/^\s|\s$/.test(raw)) {
    setFieldValidity(box, "invalid", "Лишние пробелы по краям");
    return;
  }
  if (raw.indexOf(",") !== -1) {
    setFieldValidity(box, "invalid", "Одно имя — без запятых");
    return;
  }
  if (PROXIES_SPECIALS.has(raw) || knownGroups().has(raw)) {
    setFieldValidity(box, "ok");
  } else {
    setFieldValidity(box, "invalid", "Неизвестная прокси-группа (регистрозависимо). Допустимы группы + DIRECT/REJECT/REJECT-DROP/PASS.");
  }
}

function initFieldValidators() {
  const validators = {
    use: validateUseInput,
    proxies: validateProxiesInput,
    exclude_type: validateExcludeTypeInput,
    proxy_name: validateProxyNameInput,
  };
  document.querySelectorAll(".field-validated").forEach((box) => {
    const kind = box.dataset.validate;
    const fn = validators[kind];
    if (!fn) return;
    const input = box.querySelector("input, textarea");
    if (!input) return;
    const run = () => fn(input);
    input.addEventListener("input", run);
    input.addEventListener("change", run);
    run();
  });
  // Re-validate when other ENVs change (providers list might've grown).
  window.addEventListener("storage", (e) => {
    if (!e.key || !e.key.startsWith("mihomo-env:")) return;
    document.querySelectorAll(".field-validated").forEach((box) => {
      const kind = box.dataset.validate;
      const fn = validators[kind];
      if (!fn) return;
      const input = box.querySelector("input, textarea");
      if (input) fn(input);
    });
  });
}

// ===== Sticky page tabs + modified-count badges =====

function activeTabKey() {
  return "mihomo-tab:" + location.pathname;
}

function activatePageTab(tabId) {
  const tabs = document.querySelectorAll(".page-tabs .page-tab");
  const panels = document.querySelectorAll(".tab-panel");
  if (!tabs.length || !panels.length) return;
  let matched = false;
  panels.forEach((p) => {
    const on = p.dataset.tab === tabId;
    p.hidden = !on;
    if (on) matched = true;
  });
  if (!matched) {
    const first = tabs[0] && tabs[0].dataset.tab;
    if (first) {
      panels.forEach((p) => { p.hidden = p.dataset.tab !== first; });
      tabId = first;
    }
  }
  tabs.forEach((btn) => {
    const on = btn.dataset.tab === tabId;
    btn.classList.toggle("active", on);
    btn.setAttribute("aria-selected", on ? "true" : "false");
  });
  try { Store.set(activeTabKey(), tabId); } catch (e) {}
  updateCommandVisibility();
}

// Вкладка SOCKS* не рисуется в навигации, пока таких env нет, но сама секция
// на странице есть — иначе из панели нельзя было бы завести первый SOCKS.
function revealSocksTab() {
  const nav = document.querySelector(".page-tabs");
  if (!nav) return;
  let btn = nav.querySelector('.page-tab[data-tab="socks"]');
  if (!btn) {
    btn = document.createElement("button");
    btn.type = "button";
    btn.className = "page-tab";
    btn.dataset.tab = "socks";
    btn.setAttribute("role", "tab");
    btn.setAttribute("aria-selected", "false");
    btn.innerHTML = '<span class="page-tab-label">SOCKS* (устар.)</span>' +
      '<span class="badge badge-changed" data-kind="changed" hidden></span>' +
      '<span class="badge badge-error" data-kind="error" hidden></span>';
    btn.addEventListener("click", () => activatePageTab("socks"));
    const veth = nav.querySelector('.page-tab[data-tab="veth"]');
    nav.insertBefore(btn, veth || null);
  }
  activatePageTab("socks");
}

function initPageTabs() {
  const nav = document.querySelector(".page-tabs");
  if (!nav) return;
  nav.querySelectorAll(".page-tab").forEach((btn) => {
    btn.addEventListener("click", () => {
      const id = btn.dataset.tab;
      activatePageTab(id);
      // Update hash without scroll jump
      if (history && history.replaceState) {
        history.replaceState(null, "", "#" + encodeURIComponent(id));
      } else {
        location.hash = id;
      }
    });
  });
  window.addEventListener("hashchange", () => {
    const id = decodeURIComponent(location.hash.slice(1));
    if (id && nav.querySelector('.page-tab[data-tab="' + CSS.escape(id) + '"]')) {
      activatePageTab(id);
    }
  });
  // Pick initial tab: URL hash > localStorage > first
  const fromHash = decodeURIComponent(location.hash.slice(1));
  const fromLs = (() => { try { return Store.get(activeTabKey()) || ""; } catch (e) { return ""; } })();
  const firstId = nav.querySelector(".page-tab") && nav.querySelector(".page-tab").dataset.tab;
  const candidates = [fromHash, fromLs, firstId].filter(Boolean);
  let initial = firstId;
  for (const c of candidates) {
    if (nav.querySelector('.page-tab[data-tab="' + CSS.escape(c) + '"]')) { initial = c; break; }
  }
  activatePageTab(initial);
}

// Walks every named form field, marks both the input and its nearest visual
// container (.field / .toggle / .env-row) as modified. Updates the status <i>
// indicator if present. Handles dynamic rows (LINK/SUB_LINK/SOCKS/etc) too.
function refreshFieldMarkers() {
  // Reset: drop all field-modified markers and restore server statuses.
  document.querySelectorAll("#envForm .field-modified").forEach((el) => el.classList.remove("field-modified"));
  document.querySelectorAll("#envForm i[data-server-status]").forEach((el) => {
    el.textContent = el.dataset.serverStatus;
    delete el.dataset.serverStatus;
  });

  document.querySelectorAll("#envForm input[name], #envForm textarea[name], #envForm select[name]").forEach((input) => {
    if (input.type === "submit" || input.type === "button") return;
    if (!input.name) return;
    // Скрытый секрет не «изменён»: поле пустое не потому что его очистили,
    // а потому что сервер не печатает значение в HTML.
    if (isSecretHidden(input)) return;
    const original = Store.get(originalKey(input.name));
    if (original === null) return;
    const current = fieldValue(input);
    const originalPresent = originalWasPresent(input.name);
    const modified = originalPresent ? current !== original : (current !== original && current !== "");
    input.dataset.modified = modified ? "true" : "false";
    if (!modified) return;

    // Mark closest visual container: prefer .field / .toggle (server-rendered
    // fields), fall back to .env-row (dynamic rows like LINK/SUB_LINK/SOCKS).
    const box = input.closest(".field, .toggle") || input.closest(".dns-list-editor") || input.closest(".env-row");
    if (box) box.classList.add("field-modified");

    const statusEl = box && box.querySelector(":scope > .field-meta > i, :scope > i");
    if (statusEl) {
      statusEl.dataset.serverStatus = statusEl.textContent;
      statusEl.textContent = "modified";
    }
  });
  // «default» стоит почти в каждой карточке и ничего не сообщает: видны
  // только set, new и modified, текст статуса остаётся для логики выше.
  document.querySelectorAll("#envForm .field-meta > i, #envForm .field > i, #envForm .toggle > i, #envForm .dns-list-editor > i").forEach((el) => {
    el.classList.toggle("status-default", el.textContent.trim() === "default");
  });
}

// Count modified by inspecting actual inputs (works for dynamic rows where
// .field-modified class might not be applied to a single anchor box).
function countModifiedInScope(scope) {
  if (!scope) return 0;
  let n = 0;
  scope.querySelectorAll("input[name], textarea[name], select[name]").forEach((input) => {
    if (input.type === "submit" || input.type === "button") return;
    if (!input.name) return;
    // Скрытый секрет не «изменён»: поле пустое не потому что его очистили,
    // а потому что сервер не печатает значение в HTML.
    if (isSecretHidden(input)) return;
    const original = Store.get(originalKey(input.name));
    if (original === null) return;
    const originalPresent = originalWasPresent(input.name);
    const current = fieldValue(input);
    if (originalPresent ? current !== original : (current !== original && current !== "")) n += 1;
  });
  return n;
}

function countInvalidInScope(scope) {
  if (!scope) return 0;
  return scope.querySelectorAll(".field-invalid").length;
}

function setBadge(badgeEl, count) {
  if (!badgeEl) return;
  if (count > 0) {
    badgeEl.textContent = String(count);
    badgeEl.hidden = false;
  } else {
    badgeEl.hidden = true;
    badgeEl.textContent = "";
  }
}

function updateTabBadges() {
  document.querySelectorAll(".page-tabs .page-tab").forEach((btn) => {
    const panel = document.querySelector('.tab-panel[data-tab="' + CSS.escape(btn.dataset.tab) + '"]');
    setBadge(btn.querySelector('.badge[data-kind="changed"]'), countModifiedInScope(panel));
    setBadge(btn.querySelector('.badge[data-kind="error"]'),   countInvalidInScope(panel));
  });
}

// Side-nav badges: both changed-count and error-count are cross-page,
// computed from localStorage. Invalid status is persisted by setFieldValidity
// under mihomo-invalid:<name>, paired with mihomo-page:<name>.
function updateNavBadges() {
  const byPathChanged = {};
  const byPathErrors = {};
  for (const key of Store.keys()) {
    if (!key) continue;
    if (key.startsWith("mihomo-env:")) {
      const name = key.slice("mihomo-env:".length);
      const cur = Store.get(key) || "";
      const orig = Store.get(originalKey(name));
      if (orig === null) continue;
      const present = originalWasPresent(name);
      if (present ? cur === orig : (cur === orig || cur === "")) continue;
      const path = Store.get(pageKey(name));
      if (!path) continue;
      byPathChanged[path] = (byPathChanged[path] || 0) + 1;
    } else if (key.startsWith("mihomo-invalid:")) {
      const name = key.slice("mihomo-invalid:".length);
      const path = Store.get(pageKey(name));
      if (!path) continue;
      byPathErrors[path] = (byPathErrors[path] || 0) + 1;
    }
  }
  // For the current page, prefer the live DOM count — it reflects the most
  // recent validator pass before persistence has caught up.
  const currentPath = location.pathname;
  const errorsHere = document.querySelectorAll("#envForm .field-invalid").length;
  byPathErrors[currentPath] = errorsHere;

  document.querySelectorAll(".side nav a").forEach((a) => {
    const href = a.getAttribute("href") || "";
    const absPath = href.startsWith("/") ? href : "/" + href.replace(/^\.\//, "");
    let changed = 0;
    let errors = 0;
    for (const p in byPathChanged) {
      if (p === absPath || p.endsWith("/" + href) || p === href) changed += byPathChanged[p];
    }
    for (const p in byPathErrors) {
      if (p === absPath || p.endsWith("/" + href) || p === href) errors += byPathErrors[p];
    }

    let changedBadge = a.querySelector('.nav-badge[data-kind="changed"]');
    if (!changedBadge) {
      changedBadge = document.createElement("span");
      changedBadge.className = "nav-badge badge-changed";
      changedBadge.dataset.kind = "changed";
      changedBadge.hidden = true;
      a.appendChild(changedBadge);
    }
    let errorBadge = a.querySelector('.nav-badge[data-kind="error"]');
    if (!errorBadge) {
      errorBadge = document.createElement("span");
      errorBadge.className = "nav-badge badge-error";
      errorBadge.dataset.kind = "error";
      errorBadge.hidden = true;
      a.appendChild(errorBadge);
    }
    setBadge(changedBadge, changed);
    setBadge(errorBadge,   errors);
  });
}

// Modified-count + error-count chips on the left-column group list
// (proxy-groups page). Mirrors updateTabBadges but scopes to .group-pane.
function updateGroupBadges() {
  document.querySelectorAll(".group-list button[data-group]").forEach((btn) => {
    const name = btn.dataset.group;
    const pane = [...document.querySelectorAll(".group-pane")].find((p) => p.dataset.group === name);
    // Right-side column wrapper so badges span the full button height
    // instead of falling into a third row under the small/prefix label.
    let holder = btn.querySelector(".group-badges");
    if (!holder) {
      holder = document.createElement("span");
      holder.className = "group-badges";
      btn.appendChild(holder);
    }
    let changedBadge = holder.querySelector('.nav-badge[data-kind="changed"]');
    if (!changedBadge) {
      changedBadge = document.createElement("span");
      changedBadge.className = "nav-badge badge-changed";
      changedBadge.dataset.kind = "changed";
      changedBadge.hidden = true;
      holder.appendChild(changedBadge);
    }
    let errorBadge = holder.querySelector('.nav-badge[data-kind="error"]');
    if (!errorBadge) {
      errorBadge = document.createElement("span");
      errorBadge.className = "nav-badge badge-error";
      errorBadge.dataset.kind = "error";
      errorBadge.hidden = true;
      holder.appendChild(errorBadge);
    }
    setBadge(changedBadge, countModifiedInScope(pane));
    setBadge(errorBadge,   countInvalidInScope(pane));
  });
}

// Walk localStorage for env names that *had* a server value but now have an
// empty draft — these are the names that will turn into /container/envs/remove
// commands. Without this panel a user shuffling indexed rows can't tell why
// the command output also contains a remove (e.g. LINK10 → LINK11 leaves
// LINK10 as a pending removal because LINK10 was the on-server slot).
function collectPendingRemovals() {
  const list = [];
  const seen = new Set();
  for (const key of Store.keys()) {
    if (!key || !key.startsWith("mihomo-env:")) continue;
    const name = key.slice("mihomo-env:".length);
    if (seen.has(name)) continue;
    seen.add(name);
    const cur = Store.get(key) || "";
    if (cur !== "") continue;                            // still has a value
    const orig = Store.get(originalKey(name));
    if (!originalWasPresent(name)) continue;              // wasn't on server
    const path = Store.get(pageKey(name)) || "";
    list.push({name, orig, path});
  }
  // Also pick up originalKey entries with no corresponding envKey at all —
  // happens when removeEnvRow ran on a server-backed row that was later
  // deleted entirely from the draft envKey (purged by some operation).
  for (const key of Store.keys()) {
    if (!key || !key.startsWith("mihomo-original:")) continue;
    const name = key.slice("mihomo-original:".length);
    if (seen.has(name)) continue;
    const orig = Store.get(key) || "";
    // Нераскрытый секрет: original неизвестен, черновика нет — значит его
    // никто не трогал и удалять нечего.
    if (orig === SECRET_UNKNOWN) continue;
    if (!originalWasPresent(name)) continue;
    if (Store.get(envKey(name)) !== null) continue;
    seen.add(name);
    list.push({name, orig, path: Store.get(pageKey(name)) || ""});
  }
  list.sort((a, b) => a.name.localeCompare(b.name, undefined, {numeric: true}));
  return list;
}

function updatePendingRemovalsPanel() {
  const form = document.getElementById("envForm");
  if (!form) return;
  let panel = document.getElementById("pendingRemovalsPanel");
  const items = collectPendingRemovals();
  if (!panel) {
    panel = document.createElement("section");
    panel.id = "pendingRemovalsPanel";
    panel.className = "pending-removals panel";
    panel.hidden = true;
    form.insertBefore(panel, form.firstElementChild);
  }
  if (!items.length) {
    panel.hidden = true;
    panel.innerHTML = "";
    return;
  }
  panel.hidden = false;
  const intro = `<div class="pending-removals-head"><b>Будут удалены с роутера (${items.length}):</b><span>значения стоят на роутере, но в черновике пусты. Откатить — «Сбросить страницу» или «Сбросить всё».</span></div>`;
  const chips = items.map((it) => {
    const safeName = escapeAttr(it.name);
    const tip = escapeAttr(it.orig.length > 80 ? it.orig.slice(0, 77) + "…" : it.orig);
    return `<span class="pending-chip" title="Прежнее значение: ${tip}"><code>${safeName}</code></span>`;
  }).join("");
  panel.innerHTML = intro + '<div class="pending-removals-list">' + chips + '</div>';
}

// ---- Группа: пустые поля спрятаны за «+ условие» ----
// У группы обычно заполнены два-три поля из двух десятков, а на экране были
// все. Пустые редкие поля прячем и выводим кнопками под секцией: нажал —
// поле появилось. Прячем только при первом показе: поле, которое уже было
// на экране (с значением, раскрытое или очищенное сейчас), остаётся.
const GROUP_OPTIONAL_FIELDS = {
  members: { label: "+ ещё:", suffixes: ["FILTER", "EXCLUDE"] },
  pick: { label: "+ ещё:", suffixes: ["DEFAULT_SELECTED"] },
  rules: { label: "+ условие:", suffixes: ["GEOSITE", "GEOIP", "AS", "DOMAIN", "SUFFIX", "KEYWORD", "IPCIDR", "SRCIPCIDR", "DSCP", "PRIORITY", "DNS"] },
};

function refreshGroupOptionalFields() {
  document.querySelectorAll(".group-pane .group-sec[data-sec]").forEach((sec) => {
    const cfg = GROUP_OPTIONAL_FIELDS[sec.dataset.sec];
    if (!cfg) return;
    const grid = sec.querySelector(":scope > .grid");
    if (!grid) return;
    let bar = sec.querySelector(":scope > .cond-add");
    if (!bar) {
      bar = document.createElement("div");
      bar.className = "cond-add";
      bar.innerHTML = '<span class="cond-add-title"></span><div class="cond-add-chips"></div>';
      bar.querySelector(".cond-add-title").textContent = cfg.label;
      grid.after(bar);
    }
    const chips = bar.querySelector(".cond-add-chips");
    sec.querySelectorAll(".field[data-env]").forEach((box) => {
      const env = box.dataset.env || "";
      if (!cfg.suffixes.some((suf) => env.endsWith("_" + suf))) return;
      const input = box.querySelector("input[name], select[name], textarea[name]");
      if (!input) return;
      const shown = box.dataset.condShown === "1";
      const empty = fieldValue(input) === "" && input.dataset.modified !== "true" && document.activeElement !== input;
      let chip = chips.querySelector('[data-cond-for="' + CSS.escape(env) + '"]');
      if (shown || !empty) {
        box.dataset.condShown = "1";
        box.classList.remove("cond-hidden");
        if (chip) chip.remove();
        return;
      }
      box.classList.add("cond-hidden");
      if (!chip) {
        chip = document.createElement("button");
        chip.type = "button";
        chip.className = "chip";
        chip.dataset.condFor = env;
        chip.textContent = (box.querySelector(":scope > span > b") || {}).textContent || env;
        chip.addEventListener("click", () => {
          box.dataset.condShown = "1";
          box.classList.remove("cond-hidden");
          chip.remove();
          bar.hidden = !chips.children.length;
          input.focus();
        });
        chips.appendChild(chip);
      }
    });
    bar.hidden = !chips.children.length;
  });
}

function refreshAllBadges() {
  if (typeof updatePendingCounter === "function") updatePendingCounter();
  refreshFieldMarkers();
  refreshGroupOptionalFields();
  updateTabBadges();
  updateNavBadges();
  updateGroupBadges();
  updatePendingRemovalsPanel();
}

function bootstrapUI() {
  applyTheme(Store.get("mihomo-theme") || "dark");
  const envListInput = document.getElementById("commandEnvList");
  if (envListInput) envListInput.value = Store.get("mihomo-command-env-list") || defaultEnvListName;
  wireFieldEvents(document.getElementById("envForm"));
  normalizeFieldMeta(document);
  enhanceIndexedRows(document);
  document.querySelectorAll(".rows").forEach(sortIndexedRows);
  cleanupRemovedIndexedRows();
  restoreMissingIndexedRows();
  initDragAndDropForAll();
  initGroupEditor();
  initHeadersEditors(document);
  initWgEndpointEditors(document);
  initMixedUsers(document);
  initGatewayRows(document);
  initPasswordToggles(document);
  initPageTabs();
  initSocksEditor();
  initProviderRows();
  initRuleSetRows();
  initProviderMountLists();
  initFieldValidators();
  initToolsPage();
  initBlockcheck();
  initBlockcheck1();
  initByedpiCheck();
  renderRulesPreview();
  quickSiteInit();
  initLiveFiles();
  restoreLastCommands();
  refreshAllBadges();
  document.querySelectorAll("#envForm input[name], #envForm textarea[name], #envForm select[name]").forEach((el) => {
    el.addEventListener("input", renderRulesPreview);
    el.addEventListener("change", renderRulesPreview);
    el.addEventListener("input", refreshAllBadges);
    el.addEventListener("change", refreshAllBadges);
  });
  // Delegated catcher: any input bubbling up from dynamically-added rows
  // (LINK/SUB_LINK/SOCKS/ZAPRET extra fields, group panes added at runtime,
  // SOCKS sub-fields that write to hidden inputs, etc.) also triggers badge
  // and field-marker refresh.
  const envForm = document.getElementById("envForm");
  if (envForm) {
    envForm.addEventListener("input",  refreshAllBadges);
    envForm.addEventListener("change", refreshAllBadges);
    envForm.addEventListener("input",  renderRulesPreview);
    envForm.addEventListener("change", renderRulesPreview);
  }
  window.addEventListener("storage", (event) => {
    if (event.key && event.key.startsWith("mihomo-env:")) {
      renderRulesPreview();
      refreshAllBadges();
    }
  });
  document.querySelectorAll(".dns-policy-row input").forEach((input) => input.addEventListener("input", syncDnsPolicy));
  syncDnsPolicy();
  initStrategyRows();
  initDnsListEditors();
  const requestedYaml = decodeURIComponent(location.hash.slice(1));
  const requestedButton = requestedYaml ? [...document.querySelectorAll(".file-list button")].find((btn) => btn.dataset.name === requestedYaml) : null;
  const first = requestedButton || document.querySelector(".file-list button");
  if (first) switchYaml(first.dataset.name);
}

// Меню слева на узком экране свёрнуто в одну кнопку с названием страницы.
function toggleSideNav(btn) {
  const side = btn.closest(".side");
  const open = !side.classList.contains("nav-open");
  side.classList.toggle("nav-open", open);
  btn.setAttribute("aria-expanded", open ? "true" : "false");
}

document.addEventListener("DOMContentLoaded", () => {
  const current = document.querySelector(".side nav a.active");
  const label = document.querySelector(".nav-toggle-current");
  // Без значка: он в <span> перед названием.
  const title = current ? [...current.childNodes].filter((n) => n.nodeType === Node.TEXT_NODE).map((n) => n.textContent).join("").trim() : "";
  if (label) label.textContent = title || "Меню";
});

// Меню «⋯» в шапке закрывается кликом мимо него и после выбора пункта.
document.addEventListener("click", (e) => {
  document.querySelectorAll(".more-menu[open]").forEach((menu) => {
    if (!menu.contains(e.target) || e.target.closest(".more-menu-list button")) menu.open = false;
  });
});

document.addEventListener("DOMContentLoaded", () => {
  // Черновик с сервера тянем ДО инициализации формы: секретные ключи живут
  // только в памяти вкладки, поэтому на каждой загрузке страницы состояние
  // приходит с сервера, а не из localStorage. Чистый браузер без кеша и кук
  // получает ровно то же самое.
  initDraftNavigationGuard();
  initSecretAutoReveal();
  draftLoadFromServer().then(() => bootstrapUI());
});

// Emergency flush before tab close / navigate so we don't lose the last
// few keystrokes that haven't been debounced yet.
function draftFlushSync() {
  if (draftSyncTimer) { clearTimeout(draftSyncTimer); draftSyncTimer = null; }
  const data = JSON.stringify(draftCollect());
  const url = "/cgi-bin/draft";
  if (typeof navigator !== "undefined" && navigator.sendBeacon) {
    try { navigator.sendBeacon(url, new Blob([data], { type: "application/json" })); } catch (e) {}
  } else {
    try {
      const xhr = new XMLHttpRequest();
      xhr.open("POST", url, false);
      xhr.setRequestHeader("Content-Type", "application/json");
      xhr.send(data);
    } catch (e) {}
  }
}
window.addEventListener("beforeunload", draftFlushSync);
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "hidden") draftFlushSync();
});

// ===== Blockcheck (DPI strategy scanner) =====

const BC = {
  inited: false,
  jobId: null,
  pollTimer: null,
  pollInFlight: false,
  offset: 0,
  results: [],
  counts: { ok: 0, fail: 0, skip: 0, flaky: 0 },
  seenStrategies: new Set(),  // защита от двойного учёта event'а на UI
  summary: null,              // итог подбора: класс, лучшие, повтор, лестница
};
function bcSummaryReset() {
  BC.summary = { cls: {}, ready: "", ladder: null, retest: [], verdict: null, died: new Set(), retesting: 0 };
}
bcSummaryReset();
const BC_JOB_KEY = "mihomo-bc-job";

function initBlockcheck() {
  if (!document.getElementById("bcDomains")) return;
  // Идемпотентность: если функция уже отработала (повторный init из других
  // render-цепочек Mihomo UI), не вешать второй input-listener и не плодить
  // второй setInterval — иначе каждый event ndjson обрабатывался бы N раз
  // и счётчики пухли (наблюдаемое было 8635 при 1075 done — 2-3 параллельных таймера).
  if (BC.inited) return;
  BC.inited = true;

  try {
    const saved = Store.get("mihomo-bc-domains");
    if (saved) document.getElementById("bcDomains").value = saved;
  } catch (e) {}
  document.getElementById("bcDomains").addEventListener("input", (e) => {
    try { Store.set("mihomo-bc-domains", e.target.value); } catch (e2) {}
    // Дублируем в server-side draft (/dev/shm/mihomo-ui/draft.json) чтобы значения
    // переживали закрытие браузера даже если localStorage чистится приватными
    // настройками. По /dev/shm — сбрасываются только рестартом контейнера.
    draftSaveDebounced();
  });

  // Остальные контролы формы blockcheck — persist по id в mihomo-bc-form:<id>.
  // Используется и в draftCollect (см. DRAFT_KEYS_RE), чтобы значения уезжали
  // на сервер вместе с остальным черновиком и переживали F5 / переоткрытие.
  const bcPersistFields = [
    "bcWorkers", "bcLevel", "bcAttempts", "bcHardMinKb", "bcRndRepeats", "bcYoutubeQuality",
    "bcTestHttp", "bcTestTls12", "bcTestTls13", "bcTestQuic",
    "bcUseFakebin",
    "bcCustomArgs",
    "bcCustomHttp", "bcCustomTls12", "bcCustomTls13", "bcCustomQuic",
  ];
  bcPersistFields.forEach((id) => {
    const el = document.getElementById(id);
    if (!el) return;
    const key = "mihomo-bc-form:" + id;
    try {
      const v = Store.get(key);
      if (v !== null) {
        if (el.type === "checkbox") el.checked = v === "1";
        else el.value = v;
      }
    } catch (e) {}
    const ev = el.type === "checkbox" || el.tagName === "SELECT" ? "change" : "input";
    el.addEventListener(ev, () => {
      try {
        const val = el.type === "checkbox" ? (el.checked ? "1" : "0") : el.value;
        Store.set(key, val);
      } catch (e2) {}
      draftSaveDebounced();
    });
  });

  const filter = document.getElementById("bcFilterOk");
  if (filter) filter.addEventListener("change", bcApplyFilter);

  // Recover an in-flight or recently-finished job after page reload.
  let savedJob = null;
  try { savedJob = Store.get(BC_JOB_KEY); } catch (e) {}
  if (savedJob) {
    bcResumeJob(savedJob);
    return;
  }
  // localStorage пуст — спрашиваем сервер «есть ли активный job?».
  // Сценарий: пользователь нажал Запустить, gen-strategies генерит ~5-10с,
  // закрыл браузер до того как client успел сделать setItem(JOB_KEY).
  // Сервер job уже создал и запустил — UI должен подобрать.
  fetch("/cgi-bin/blockcheck2-status?discover=1")
    .then(r => r.json()).then(data => {
      if (data && data.ok && data.job_id) {
        try { Store.set(BC_JOB_KEY, data.job_id); } catch (e) {}
        bcResumeJob(data.job_id);
      }
    }).catch(() => {});
}

function bcResumeJob(jobId) {
  BC.jobId = jobId;
  bcSetStatus("восстановлен job " + jobId + "…", true);
  if (BC.pollTimer) { clearInterval(BC.pollTimer); BC.pollTimer = null; }
  BC.pollTimer = setInterval(blockcheck2Poll, 1000);
  blockcheck2Poll();
}

function bcSetStatus(text, busy) {
  const el = document.getElementById("bcStatus");
  if (el) el.textContent = text;
  document.getElementById("bcCancelBtn").disabled = !busy;
  document.getElementById("bcStartBtn").disabled  = busy;
}

function bcAppendLog(text) {
  if (!text) return;
  const pre = document.getElementById("bcLog");
  if (!pre) return;
  if (pre.textContent.indexOf("(пусто") === 0) pre.textContent = "";
  pre.textContent += text;
  pre.scrollTop = pre.scrollHeight;
}

function bcUpdateCounts() {
  document.getElementById("bcCounts").hidden = false;
  document.getElementById("bcCountOk").textContent   = BC.counts.ok   + " рабочих";
  document.getElementById("bcCountFail").textContent = BC.counts.fail + " не сработали" +
    (BC.counts.flaky ? " (" + BC.counts.flaky + " нестабильно)" : "");
  document.getElementById("bcCountSkip").textContent = BC.counts.skip + " пропущено";
}

function bcApplyFilter() {
  const onlyOk = document.getElementById("bcFilterOk").checked;
  document.querySelectorAll("#bcTable tbody tr").forEach((tr) => {
    if (onlyOk && !tr.classList.contains("bc-row-ok")) tr.hidden = true;
    else tr.hidden = false;
  });
}

// Apply the filter every time we add a new row, otherwise newly-arrived
// `fail` rows would appear even when "only working" is checked.
function bcApplyFilterToRow(tr) {
  const onlyOk = document.getElementById("bcFilterOk").checked;
  if (onlyOk && !tr.classList.contains("bc-row-ok")) tr.hidden = true;
}

function bcHandleEvent(ev) {
  if (!ev || !ev.type) return;
  switch (ev.type) {
    case "start": {
      bcSetStatus("инициализация (workers=" + (ev.workers || "?") + ")", true);
      break;
    }
    case "resolve": {
      bcSetStatus("резолв " + (ev.host || "") + " → " + (ev.ip || ""), true);
      break;
    }
    case "resolve_fail": {
      bcAppendLog("[resolve_fail] " + (ev.host || "") + "\n");
      break;
    }
    case "link_preflight": {
      bcAppendLog("предпроверка ссылки " + (ev.host || "") + ": HTTP " +
                  (ev.status || "?") + "\n");
      break;
    }
    case "link_expired": {
      bcAppendLog("⚠ " + (ev.msg ||
        "ссылка на видео устарела (403) — замените googlevideo-ссылку") + "\n");
      bcSetStatus("ссылка на видео устарела (403)", false);
      break;
    }
    case "nft_ready": {
      bcSetStatus("nft готов, начинаю перебор", true);
      break;
    }
    case "queue": {
      const total = parseInt(ev.total, 10) || 0;
      const bar = document.getElementById("bcProgressBar");
      const txt = document.getElementById("bcProgressText");
      document.getElementById("bcProgress").hidden = false;
      bar.max = total;
      bar.value = 0;
      txt.textContent = "0 / " + total;
      bcSetStatus("тестирую " + total + " стратегий", true);
      break;
    }
    case "strategy_start": {
      const cur = document.getElementById("bcCurrent");
      if (cur) cur.textContent = "▶ " + (ev.name || "");
      break;
    }
    case "progress": {
      const bar = document.getElementById("bcProgressBar");
      const txt = document.getElementById("bcProgressText");
      bar.value = parseInt(ev.done, 10) || 0;
      txt.textContent = (ev.done || 0) + " / " + (ev.total || 0);
      break;
    }
    case "strategy": {
      // Дубль того же strategy-события — отбрасываем, иначе при повторной
      // обработке ndjson (F5, race fetch'ей) счётчики и таблица плодятся.
      const sig = (ev.name || "") + "|" + (ev.ts || "");
      if (BC.seenStrategies.has(sig)) break;
      BC.seenStrategies.add(sig);
      const pass = parseInt(ev.pass, 10) || 0;
      const fail = parseInt(ev.fail, 10) || 0;
      const flaky = parseInt(ev.flaky, 10) || 0;
      if (pass > 0) BC.counts.ok++;
      else if (fail > 0 || flaky > 0) { BC.counts.fail++; if (flaky > 0) BC.counts.flaky++; }
      else BC.counts.skip++;
      BC.results.push(ev);
      bcRenderResultsRow(ev);
      bcUpdateCounts();
      // Recompute combined-from-best whenever a new row arrives.
      // Throttle: при потоке strategy-событий перестраивать DOM на каждый кадр
      // дорого; склеиваем до 250мс через requestAnimationFrame.
      if (pass > 0) {
        try { bcCombinedRefreshThrottled(); } catch (e) {}
      }
      // Custom-test inline result widget: this row came from the user's
      // "test one strategy" button — show pass/fail right next to it.
      if (BC.lastCustomTag && ev.name === BC.lastCustomTag) {
        const cr = document.getElementById("bcCustomResult");
        if (cr) {
          if (pass > 0) {
            cr.textContent = "✓ pass=" + pass + " · " + (ev.detail || "");
            cr.className = "bc-custom-result ok";
          } else {
            cr.textContent = "✗ fail=" + (ev.fail || 0) + " · " + (ev.detail || "");
            cr.className = "bc-custom-result fail";
          }
        }
        BC.lastCustomTag = null;
      }
      break;
    }
    case "strategy_skip": {
      BC.counts.skip++;
      bcUpdateCounts();
      break;
    }
    case "retest_start": {
      BC.summary.retesting = parseInt(ev.count, 10) || 0;
      bcSetStatus("повторная проверка лучших (" + BC.summary.retesting + ")…", true);
      bcSummaryRender();
      break;
    }
    case "retest": {
      BC.summary.retest.push(ev);
      bcSummaryRender();
      break;
    }
    case "retest_verdict": {
      BC.summary.verdict = ev;
      BC.summary.died = new Set((ev.died || "").split(" ").filter(Boolean));
      bcSummaryRender();
      try { bcCombinedRefresh(); } catch (e) {}
      break;
    }
    case "class": {
      BC.summary.cls[ev.ver || "?"] = ev;
      bcSummaryRender();
      break;
    }
    case "ready": {
      BC.summary.ready = ev.args || "";
      bcSummaryRender();
      break;
    }
    case "ladder": {
      BC.summary.ladder = ev;
      bcSummaryRender();
      break;
    }
    case "warn":
    case "error":
      bcAppendLog("[" + ev.type + "] " + (ev.msg || "") + "\n");
      if (ev.type === "error") bcSetStatus("ошибка: " + (ev.msg || ""), false);
      break;
    case "end": {
      bcSetStatus("готово (" + BC.counts.ok + " рабочих из " + BC.results.length + ")", false);
      document.getElementById("bcDownloadBtn").disabled = false;
      const cur = document.getElementById("bcCurrent");
      if (cur) cur.textContent = "";
      if (BC.pollTimer) { clearInterval(BC.pollTimer); BC.pollTimer = null; }
      // Финальный refresh без throttle — гарантируем что combined-блок
      // отрисовал ВСЕ найденные комбинации, а не последний промежуточный кадр.
      try { bcCombinedRefresh(); } catch (e) {}
      break;
    }
  }
}

// Ранг стратегии — как bc_ranked в blockcheck2/report.sh: сначала без единой
// неудачной и нестабильной пробы (и не умершие при повторной проверке),
// затем больше прошедших проб, затем дешевле (bcCost).
function bcCost(args) {
  let c = 0;
  for (const t of String(args || "").split(/\s+/)) {
    if (t.startsWith("--lua-desync=")) {
      c += 10;
      for (const v of t.split(":")) {
        if (/^repeats=\d+$/.test(v)) c += parseInt(v.slice(8), 10);
        else if (v.startsWith("seqovl=")) c += 2;
        else if (v.startsWith("pos=")) c += (v.match(/,/g) || []).length;
      }
      if (/fake|blob=/.test(t)) c += 3;
    } else if (t === "--payload=all") c += 8;
    else if (t.startsWith("--blob=")) c += 2;
  }
  return c;
}
function bcRank(ev) {
  const pass = parseInt(ev.pass, 10) || 0;
  const full = pass > 0 && !(parseInt(ev.fail, 10) || 0) && !(parseInt(ev.flaky, 10) || 0) &&
    !(BC.summary && BC.summary.died.has(ev.name)) ? 1 : 0;
  return full * 1e7 + pass * 1e4 + (9999 - Math.min(bcCost(ev.args), 9999));
}
function bcRankSort(arr) {
  return arr.slice().sort((a, b) => bcRank(b) - bcRank(a) || String(a.name).localeCompare(String(b.name)));
}
function bcVerLabel(v) {
  return v === "tls12" ? "TLS 1.2" : v === "tls13" ? "TLS 1.3" : (v || "?");
}
function bcRetestText(v) {
  if (v === "stable") return "лучшие TLS-стратегии пережили повтор — признаков адаптивного DPI нет";
  if (v === "partial") return "часть лучших не пережила повтор — DPI, похоже, адаптивный; они опущены вниз";
  if (v === "adaptive") return "ни одна из лучших не пережила повтор — DPI адаптивный: берите лестницу или туннель";
  return v || "";
}
const BC_CLASS_HINT = {
  "L0-": "Хватит простой нарезки — начните с минимальной строки.",
  "L0": "Нужен обратный порядок (multidisorder) — прямой разрез DPI собирает.",
  "anomaly": "Опирайтесь на прямой разрез: multisplit или seqovl.",
  "L2": "Нарезка работает только вместе с фейком — берите строки с fake/fakeddisorder.",
  "fake": "DPI верит фейку, но режет нарезку — берите голый фейк.",
  "new": "Сработали только клон-фейк или эхо — корпусный класс для них не определён.",
  "sld": "Работает только разрез на границе SLD (pos=sld).",
  "none": "Корпус не пробил DPI — смотрите остальные строки, поднимите уровень или включите ×fakebin.",
};
function bcArgsBlock(args, name) {
  const a = escapeAttr(args || "");
  return `<textarea class="bc-combined-args" readonly rows="2">${a}</textarea>` +
    `<div class="bc-combined-row-actions">` +
      `<button type="button" class="primary" title="Добавить новую строку ZAPRET2_CMD с этими аргументами (затем сохранить и применить команды MikroTik)" data-args="${a}" data-name="${escapeAttr(name || "strategy")}" onclick="bcApplyStrategy(this)">→ ZAPRET2_CMD</button>` +
      `<button type="button" data-args="${a}" onclick="bcCombinedCopyOne(this)">⧉</button>` +
    `</div>`;
}
// «Итог подбора»: класс DPI, повторная проверка, готовая строка, лестница.
function bcSummaryRender() {
  const box = document.getElementById("bcSummaryBox");
  const body = document.getElementById("bcSummaryBody");
  if (!box || !body || !BC.summary) return;
  const S = BC.summary;
  const parts = [];
  const vers = Object.keys(S.cls).sort();
  if (vers.length) {
    let h = `<div class="bc-combined-row"><div class="bc-combined-tag">Класс DPI — по диагностическому корпусу cls01…cls34</div>`;
    for (const v of vers) {
      const c = S.cls[v];
      h += `<div class="bc-summary-line"><b>${bcVerLabel(v)}: ${escapeAttr(c["class"] || "?")}</b> — ${escapeAttr(c.verdict || "")}. ` +
        `${escapeAttr(BC_CLASS_HINT[c["class"]] || "")}<br><small>стабильно прошли строки: ${escapeAttr(c.stable || "нет")}</small></div>`;
    }
    const recs = [...new Set(vers.map(v => S.cls[v].args).filter(Boolean))];
    if (recs.length) {
      h += `<div class="bc-combined-tag">Минимальная рабочая строка корпуса${recs.length > 1 ? " (у TLS 1.2 и 1.3 разные)" : ""}</div>`;
      for (const a of recs) h += bcArgsBlock(a, "class-min");
    }
    parts.push(h + `</div>`);
  }
  if (S.retesting || S.verdict) {
    let h = `<div class="bc-combined-row"><div class="bc-combined-tag">Повторная проверка лучших TLS-стратегий сразу после прогона</div>`;
    for (const r of S.retest) {
      const ok = (parseInt(r.pass, 10) || 0) > 0 && !(parseInt(r.fail, 10) || 0) && !(parseInt(r.flaky, 10) || 0);
      h += `<div class="bc-summary-line">${ok ? "✓" : "✗"} <code>${escapeAttr(r.name || "")}</code> <small>${escapeAttr(r.detail || "")}</small></div>`;
    }
    h += `<div class="bc-summary-line">${S.verdict ? "<b>" + escapeAttr(bcRetestText(S.verdict.verdict)) + "</b>" : "идёт…"}</div>`;
    parts.push(h + `</div>`);
  }
  if (S.ready) {
    parts.push(`<div class="bc-combined-row"><div class="bc-combined-tag">Готовая строка: лучшая HTTP + лучшая TLS + QUIC</div>${bcArgsBlock(S.ready, "best")}</div>`);
  }
  if (S.ladder && S.ladder.combined) {
    parts.push(`<div class="bc-combined-row"><div class="bc-combined-tag">Лестница: ${escapeAttr(S.ladder.steps || "?")} ступеней TLS через circular — ` +
      `когда текущая стратегия перестаёт работать (RST, повторы), сама переходит к следующей. Для адаптивного или нестабильного DPI.</div>` +
      bcArgsBlock(S.ladder.combined, "ladder") + `</div>`);
  }
  if (!parts.length) { box.hidden = true; return; }
  body.innerHTML = parts.join("");
  box.hidden = false;
  const head = document.getElementById("bcSummaryHead");
  if (head) {
    const c = vers.map(v => bcVerLabel(v) + " " + (S.cls[v]["class"] || "?")).join(", ");
    head.textContent = c ? "— класс " + c : "";
  }
}

function bcHashString(s) {
  let h = 2166136261;
  for (let i = 0; i < s.length; i++) {
    h ^= s.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return h >>> 0;
}

function bcSpreadOptions(arr, salt) {
  return arr.slice().sort((a, b) => {
    const ah = bcHashString(salt + "|" + (a.name || "") + "|" + (a.args || ""));
    const bh = bcHashString(salt + "|" + (b.name || "") + "|" + (b.args || ""));
    return ah - bh;
  });
}

function bcPickOption(arr, idx) {
  return arr.length ? arr[idx % arr.length] : null;
}

// Combined-from-best: TLS is the backbone. Emit one combined row per unique
// working TLS strategy; spread found HTTP and QUIC strategies across those rows.
// This avoids the old 60-row cap and the huge http x tls x quic cross-product.

// Throttle bcCombinedRefresh — при потоке strategy-событий перестраивать DOM
// на каждое срабатывает дорого. RAF-coalescing склеивает в один кадр.
let _bcCombinedRAF = null;
function bcCombinedRefreshThrottled() {
  if (_bcCombinedRAF != null) return;
  _bcCombinedRAF = (window.requestAnimationFrame || function(cb){ return setTimeout(cb, 16); })(() => {
    _bcCombinedRAF = null;
    try { bcCombinedRefresh(); } catch (e) {}
  });
}

function bcCombinedRefresh() {
  const box  = document.getElementById("bcCombinedBox");
  const list = document.getElementById("bcCombinedList");
  if (!box || !list) return;
  const wins = BC.results.filter(r => (parseInt(r.pass, 10) || 0) > 0 && !String(r.name || "").startsWith("custom_"));
  const https = wins.filter(r => r.proto === "http");
  const tlss  = wins.filter(r => r.proto === "tls" || r.proto === "tls12" || r.proto === "tls13");
  // De-dupe by args (in case the same args got reported twice).
  const dedup = arr => {
    const seen = new Set(); const out = [];
    for (const r of arr) { if (!seen.has(r.args)) { seen.add(r.args); out.push(r); } }
    return out;
  };
  const H = dedup(https);
  const T = dedup(tlss);
  const realQ = dedup(wins.filter(r => r.proto === "quic"));
  if (!H.length && !T.length) { box.hidden = true; return; }
  const HH = bcRankSort(H);
  const TT = bcRankSort(T);
  const QQ = bcRankSort(realQ);
  const base = TT.length ? TT : (HH.length ? HH : QQ);
  const variants = [];
  for (let i = 0; i < base.length; i++) {
    const t = TT.length ? base[i] : null;
    const h = TT.length ? bcPickOption(HH, i) : (base[i].proto === "http" ? base[i] : null);
    const q = TT.length ? bcPickOption(QQ, i) : (base[i].proto === "quic" ? base[i] : bcPickOption(QQ, i));
    const parts = [];
    if (h && h.args) parts.push(h.args);
    if (t && t.args) parts.push(t.args);
    if (q && q.args) parts.push(q.args);
    if (!parts.length) continue;
    variants.push({
      combined: parts.join(" --new "),
      tag: [
        h && h.args ? "HTTP=" + h.name : "—",
        t && t.args ? "TLS="  + t.name : "—",
        q && q.args ? "QUIC=" + q.name : "—"
      ].join(", "),
    });
  }

  if (variants.length === 0) { box.hidden = true; return; }
  box.hidden = false;

  // Render. We rebuild fully each time — combined-from-best is small.
  list.innerHTML = "";
  for (const v of variants) {
    const row = document.createElement("div");
    row.className = "bc-combined-row";
    const argsAttr = v.combined.replace(/"/g, "&quot;");
    row.innerHTML =
      `<div class="bc-combined-tag">${escapeAttr(v.tag)}</div>` +
      `<textarea class="bc-combined-args" readonly rows="2">${escapeAttr(v.combined)}</textarea>` +
      `<div class="bc-combined-row-actions">` +
        `<button type="button" class="primary" title="Применить: добавить новую строку ZAPRET2_CMD на вкладке ZAPRET2 с этими аргументами (затем сохранить и применить команды MikroTik)" data-args="${argsAttr}" onclick="bcCombinedApplyOne(this)">→ ZAPRET2_CMD</button>` +
        `<button type="button" data-args="${argsAttr}" onclick="bcCombinedCopyOne(this)">⧉</button>` +
      `</div>`;
    list.appendChild(row);
  }
  document.getElementById("bcCombinedSummary").textContent =
    "— " + variants.length + " вариант(ов): база TLS " + T.length + ", HTTP " + H.length + ", QUIC " + realQ.length;
}

function bcCombinedCopyOne(btn) {
  const args = btn.dataset.args || "";
  if (!args) return;
  bcCopyFallback(args, () => {
    const o = btn.textContent;
    btn.textContent = "✓";
    setTimeout(() => { btn.textContent = o; }, 1200);
  });
}
function bcCombinedApplyOne(btn) {
  const args = btn.dataset.args || "";
  const fake = document.createElement("button");
  fake.dataset.args = args;
  fake.dataset.name = "combined";
  bcApplyStrategy(fake);
}

function bcRenderResultsRow(ev) {
  const table = document.getElementById("bcTable");
  const tbox  = document.getElementById("bcTableBox");
  if (tbox) tbox.hidden = false;
  const tbody = table.querySelector("tbody");
  const tr = document.createElement("tr");
  const pass = parseInt(ev.pass, 10) || 0;
  const flaky = parseInt(ev.flaky, 10) || 0;
  if (pass > 0) tr.classList.add("bc-row-ok");
  else if ((parseInt(ev.fail, 10) || 0) > 0 || flaky > 0) tr.classList.add("bc-row-fail");
  const args = ev.args || "";
  // Every row gets a copy button so users can grab strategies that didn't
  // pass too (sometimes they want to compare or tweak). Apply button only
  // for working ones — applying a failing strategy makes no sense.
  const argsAttr = escapeAttr(args);
  const nameAttr = escapeAttr(ev.name || "");
  const copyBtn  = args ? `<button type="button" class="ghost" title="Скопировать аргументы стратегии в буфер обмена" onclick="bcCopyStrategy(this)" data-args="${argsAttr}">⧉</button>` : "";
  const applyBtn = pass > 0 && args ? `<button type="button" class="ghost" title="Применить: добавить новую строку ZAPRET2_CMD на вкладке ZAPRET2 с этими аргументами (затем сохранить и применить команды MikroTik)" onclick="bcApplyStrategy(this)" data-args="${argsAttr}" data-name="${nameAttr}">→ ZAPRET2_CMD</button>` : "";
  tr.innerHTML =
    `<td><code title="${argsAttr}">${escapeAttr(ev.name || "")}</code></td>` +
    `<td>${escapeAttr(ev.proto || "")}</td>` +
    `<td>${pass}</td>` +
    `<td>${ev.fail || 0}</td>` +
    `<td>${flaky}</td>` +
    `<td>${ev.skip || 0}</td>` +
    `<td><small>${escapeAttr(ev.detail || "")}</small></td>` +
    `<td class="bc-row-actions">${copyBtn}${applyBtn}</td>`;
  const rank = bcRank(ev);
  tr.dataset.pass = String(pass);
  tr.dataset.rank = String(rank);
  // Insert in sorted position (rank DESC, см. bcRank). Linear walk; fine even at 1000+ rows.
  const tbody2 = tbody;
  let inserted = false;
  for (const existing of tbody2.children) {
    const ep = parseFloat(existing.dataset.rank || "0");
    if (rank > ep) {
      tbody2.insertBefore(tr, existing);
      inserted = true;
      break;
    }
  }
  if (!inserted) tbody2.appendChild(tr);
  bcApplyFilterToRow(tr);
}

// Copy strategy args to clipboard. Fallback path covers ancient browsers
// and the not-uncommon case of HTTP origin (clipboard API requires
// secure context).
function bcCopyStrategy(btn) {
  const args = btn.dataset.args || "";
  if (!args) return;
  const ok = () => {
    const orig = btn.textContent;
    btn.textContent = "✓";
    setTimeout(() => { btn.textContent = orig; }, 1200);
  };
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(args).then(ok).catch(() => bcCopyFallback(args, ok));
  } else {
    bcCopyFallback(args, ok);
  }
}
function bcCopyFallback(text, onDone) {
  const ta = document.createElement("textarea");
  ta.value = text;
  ta.style.position = "fixed";
  ta.style.left = "-9999px";
  document.body.appendChild(ta);
  ta.select();
  try { document.execCommand("copy"); if (onDone) onDone(); }
  catch (e) { window.prompt("Скопируй вручную:", text); }
  document.body.removeChild(ta);
}

// blockcheck → DPI handoff. blockcheck UI lives on /tools; ZAPRET2_CMD rows
// live on /dpi. Plain navigation drops the strategy args; we persist them
// in localStorage under a fixed key and the /dpi page picks them up on load.
const BC_PENDING_KEY = "mihomo-bc-pending-zapret2";

function bcApplyStrategy(btn) {
  const args = btn.dataset.args || "";
  const name = btn.dataset.name || "strategy";
  if (!args) return;

  if (location.pathname.endsWith("/dpi") || document.getElementById("zapret2")) {
    // Same page — apply immediately.
    bcInsertZapret2Row(args, name);
    return;
  }
  // Cross-page: stash and navigate. Pickup happens on the dpi page load
  // (see bcConsumePendingZapret2 below).
  try {
    Store.set(BC_PENDING_KEY, JSON.stringify({ args, name, ts: Date.now() }));
  } catch (e) {}
  location.href = "/cgi-bin/index?p=dpi#zapret2";
}

function bcInsertZapret2Row(args, name) {
  if (typeof addRow !== "function") return;
  // Click-add then locate the just-added row deterministically via dataset.
  const before = new Set([...document.querySelectorAll('#zapret2 .env-row')].map(r => r));
  addRow("zapret2", "ZAPRET2_CMD", false);
  // Find the freshly inserted row.
  let target = null;
  for (const r of document.querySelectorAll('#zapret2 .env-row')) {
    if (!before.has(r)) { target = r; break; }
  }
  if (!target) target = document.querySelector('#zapret2 .env-row:last-child');
  if (!target) return;
  const input = target.querySelector('.dpi-cmd') || target.querySelector('input[name^="ZAPRET2_CMD"]:not([name$="_PACKETS"])');
  if (!input) return;
  input.value = args;
  input.dispatchEvent(new Event("input",  { bubbles: true }));
  input.dispatchEvent(new Event("change", { bubbles: true }));
  input.scrollIntoView({ behavior: "smooth", block: "center" });
  input.focus();
  // Friendly toast (or fallback alert if no toast helper).
  if (typeof showToast === "function") {
    showToast("Стратегия «" + name + "» добавлена в ZAPRET2_CMD. Сохраните, чтобы применить.");
  }
}

// Run on /dpi page load to consume a pending blockcheck handoff.
function bcConsumePendingZapret2() {
  let raw = null;
  try { raw = Store.get(BC_PENDING_KEY); } catch (e) {}
  if (!raw) return;
  try { Store.remove(BC_PENDING_KEY); } catch (e) {}
  let payload;
  try { payload = JSON.parse(raw); } catch (e) { return; }
  if (!payload || !payload.args) return;
  // Ignore stale handoffs (>5 minutes) — user probably gave up.
  if (payload.ts && Date.now() - payload.ts > 5 * 60 * 1000) return;
  // Defer slightly so the rest of /dpi DOM/JS is ready (env restore, etc).
  setTimeout(() => bcInsertZapret2Row(payload.args, payload.name || "strategy"), 100);
}
// Auto-run on /dpi page load.
if (typeof window !== "undefined") {
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", () => {
      if (document.getElementById("zapret2")) bcConsumePendingZapret2();
    });
  } else if (document.getElementById("zapret2")) {
    bcConsumePendingZapret2();
  }
}

function bcDecode(b64) {
  if (!b64) return "";
  try {
    const bin = atob(b64);
    // We expect ASCII/UTF-8 from runner; pass through as-is.
    try { return decodeURIComponent(escape(bin)); } catch (e) { return bin; }
  } catch (e) { return ""; }
}

function bcFormValues() {
  const tests = [];
  if (document.getElementById("bcTestHttp").checked)  tests.push("http");
  if (document.getElementById("bcTestTls12").checked) tests.push("tls12");
  if (document.getElementById("bcTestTls13").checked) tests.push("tls13");
  if (document.getElementById("bcTestQuic").checked)  tests.push("quic");
  const fb = document.getElementById("bcUseFakebin");
  return {
    domains:     checkerDomainsValue("bcDomains"),
    workers:     parseInt(document.getElementById("bcWorkers").value, 10) || 8,
    level:       document.getElementById("bcLevel").value,
    fakebin:     fb && fb.checked ? "1" : "0",
    // Per-domain body-gate: triggered automatically when a domain line
    // contains a path (e.g. `rutracker.org/forum`). The min-KB field
    // here applies to all such domains in this run.
    hard_min_kb: parseInt(document.getElementById("bcHardMinKb").value, 10) || 16,
    rnd_repeats: parseInt(document.getElementById("bcRndRepeats").value, 10) || 2,
    attempts:    parseInt((document.getElementById("bcAttempts") || {}).value, 10) || 2,
    youtube_quality: document.getElementById("bcYoutubeQuality").value,
    tests:       tests,
  };
}

// "Test custom strategy" — wraps a single user-supplied nfqws args line in a
// 1-line strategies file and starts a normal blockcheck job with workers=1.
// The job goes through the same runner/probe pipeline as a regular run, so
// results land in the table next to the others. We emit proto=combined so
// the runner exercises the strategy against every test-type the user
// checked (HTTP / TLS 1.2 / TLS 1.3 / QUIC).
function blockcheck2Custom() {
  const args = (document.getElementById("bcCustomArgs").value || "").trim();
  const v    = bcFormValues();
  if (!args) { alert("Введите аргументы nfqws"); return; }
  if (!v.domains) { alert("Укажите хотя бы один домен (поле выше)."); return; }
  const tests = [];
  if (document.getElementById("bcCustomHttp").checked)  tests.push("http");
  if (document.getElementById("bcCustomTls12").checked) tests.push("tls12");
  if (document.getElementById("bcCustomTls13").checked) tests.push("tls13");
  if (document.getElementById("bcCustomQuic")  && document.getElementById("bcCustomQuic").checked)  tests.push("quic");
  if (!tests.length) { alert("Выберите хотя бы один протокол."); return; }

  // Если идёт подбор — НЕ пытаемся cancel+restart: рейс с lock-ом приводит
  // к подвисанию (новый POST падает на «another job is running», а custom-
  // индикатор остаётся в «тестирую…» навсегда). Просим остановить вручную.
  if (BC.jobId && document.getElementById("bcCancelBtn").disabled === false) {
    alert("Сейчас идёт подбор стратегий. Сначала остановите его кнопкой «Остановить», потом запустите custom-тест.");
    return;
  }
  // NB: deliberately NOT wiping BC.results / counts / table / combined box —
  // a custom-test should *append* to whatever the user already scanned.
  // Only the offset is reset so we read this job's ndjson from the start.
  BC.offset = 0;
  // Tag this run's strategy so the strategy-event handler can recognise it
  // as custom and update the inline result widget.
  const customTag = "custom_" + Date.now();
  BC.lastCustomTag = customTag;
  const cr = document.getElementById("bcCustomResult");
  if (cr) {
    cr.textContent = "(тестирую " + tests.join("/") + "…)";
    cr.className = "bc-custom-result running";
  }
  bcSetStatus("отправка custom-теста…", true);

  // Synthesise one strategies.list line: NAME|PROTO|ARGS. proto=combined
  // means run.sh will dispatch this strategy against every enabled test
  // type (http / tls12 / tls13).
  const line = customTag + "|combined|" + args + "\n";
  const body = new URLSearchParams();
  body.set("domains_b64",    btoa(unescape(encodeURIComponent(v.domains))));
  body.set("workers",        "1");
  body.set("tests",          tests.join(","));
  body.set("strategies_b64", btoa(unescape(encodeURIComponent(line))));
  // level is ignored when strategies_b64 is set, but send it for completeness
  body.set("level",          v.level);
  body.set("hard_min_kb",    String(v.hard_min_kb));
  body.set("rnd_repeats",    String(v.rnd_repeats));
  body.set("attempts",       String(v.attempts));
  body.set("youtube_quality", v.youtube_quality);

  fetch("/cgi-bin/blockcheck2", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString(),
  }).then(r => r.json()).then(data => {
    if (!data.ok) {
      bcSetStatus("ошибка: " + bcDecode(data.error_b64), false);
      BC.jobId = null;
      return;
    }
    BC.jobId = data.job_id;
    try { Store.set(BC_JOB_KEY, BC.jobId); } catch (e) {}
    bcSetStatus("custom-test запущен, job " + BC.jobId, true);
    BC.pollTimer = setInterval(blockcheck2Poll, 500);
    blockcheck2Poll();
  }).catch(err => {
    bcSetStatus("ошибка запуска: " + err, false);
    BC.jobId = null;
  });
}

function blockcheck2Start() {
  if (BC.jobId && document.getElementById("bcCancelBtn").disabled === false) {
    if (!window.confirm("Уже запущен job " + BC.jobId + ". Остановить и запустить новый?")) return;
    blockcheck2Cancel(true);
  }
  const v = bcFormValues();
  if (!v.domains) { alert("Укажите хотя бы один домен."); return; }
  if (!v.tests.length) { alert("Выберите хотя бы один тип теста."); return; }

  // Reset UI + останавливаем фоновое опрашивание прошлого job'а на всякий —
  // иначе оно может дописать в UI события, пока новый job ещё не стартовал.
  if (BC.pollTimer) { clearInterval(BC.pollTimer); BC.pollTimer = null; }
  BC.jobId = null;
  BC.pollInFlight = false;
  BC.results = [];
  BC.offset = 0;
  BC.counts = { ok: 0, fail: 0, skip: 0, flaky: 0 };
  BC.seenStrategies = new Set();
  bcSummaryReset();
  const sb = document.getElementById("bcSummaryBox");
  if (sb) sb.hidden = true;
  document.getElementById("bcLog").textContent = "";
  document.getElementById("bcTable").querySelector("tbody").innerHTML = "";
  const _tbox = document.getElementById("bcTableBox");
  if (_tbox) _tbox.hidden = true;
  document.getElementById("bcCounts").hidden = true;
  document.getElementById("bcProgress").hidden = true;
  document.getElementById("bcCurrent").textContent = "";
  document.getElementById("bcDownloadBtn").disabled = true;
  const cb = document.getElementById("bcCombinedBox");
  if (cb) cb.hidden = true;
  bcSetStatus("отправка запроса…", true);

  const body = new URLSearchParams();
  body.set("domains_b64", btoa(unescape(encodeURIComponent(v.domains))));
  body.set("workers", String(v.workers));
  body.set("tests", v.tests.join(","));
  body.set("level",       v.level);
  body.set("fakebin",     v.fakebin);
  body.set("hard_min_kb", String(v.hard_min_kb));
  body.set("rnd_repeats", String(v.rnd_repeats));
  body.set("attempts",    String(v.attempts));
  body.set("youtube_quality", v.youtube_quality);

  fetch("/cgi-bin/blockcheck2", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString(),
  }).then(r => r.json()).then(data => {
    if (!data.ok) {
      bcSetStatus("ошибка: " + bcDecode(data.error_b64), false);
      try { Store.remove(BC_JOB_KEY); } catch (e) {}
      BC.jobId = null;
      return;
    }
    BC.jobId = data.job_id;
    try { Store.set(BC_JOB_KEY, BC.jobId); } catch (e) {}
    bcSetStatus("запущен job " + BC.jobId, true);
    BC.pollTimer = setInterval(blockcheck2Poll, 700);
    blockcheck2Poll();
  }).catch(err => {
    bcSetStatus("ошибка запуска: " + err, false);
    BC.jobId = null;
    try { Store.remove(BC_JOB_KEY); } catch (e) {}
  });
}

function blockcheck2Poll() {
  if (!BC.jobId) return;
  // Не запускать второй fetch если предыдущий ещё в полёте — иначе при
  // тормозящем сервере очередь fetch'ей растёт, страница виснет.
  if (BC.pollInFlight) return;
  BC.pollInFlight = true;
  fetch("/cgi-bin/blockcheck2-status?job=" + encodeURIComponent(BC.jobId) + "&offset=" + BC.offset)
    .then(r => r.json()).then(data => {
      if (!data.ok) {
        // Job dir gone (server restart, manual cleanup) → reset.
        if (BC.pollTimer) { clearInterval(BC.pollTimer); BC.pollTimer = null; }
        bcSetStatus("job недоступен: " + (data.error || ""), false);
        BC.jobId = null;
        try { Store.remove(BC_JOB_KEY); } catch (e) {}
        return;
      }
      BC.offset = data.offset;
      const tail = bcDecode(data.log_b64);
      if (tail) {
        tail.split("\n").forEach(line => {
          line = line.trim();
          if (!line || line[0] !== "{") return;
          let ev;
          try { ev = JSON.parse(line); } catch (e) { return; }
          bcHandleEvent(ev);
          // Show only meaningful events in the log pane — the table and
          // progress bar already convey the rest. Without this filter the
          // log is a wall of `progress` / `strategy_start` noise.
          if (!ev.type) return;
          switch (ev.type) {
            case "progress":
            case "strategy_start":
              return;
            case "strategy":
              // Only surface working strategies in the log; failed ones
              // live in the table.
              if ((parseInt(ev.pass, 10) || 0) > 0) {
                bcAppendLog("[OK] " + ev.name + " (" + ev.proto + ") — " +
                            (ev.detail || "") + "\n");
              }
              return;
            case "start":
              bcAppendLog("=== blockcheck2 начат: workers=" + (ev.workers || "?") +
                          " tests=" + (ev.tests || "?") + " ===\n");
              return;
            case "end":
              bcAppendLog("=== blockcheck2 завершён ===\n");
              return;
            case "queue":
              bcAppendLog("В очереди: " + (ev.total || "?") + " стратегий\n");
              return;
            case "resolve":
              bcAppendLog("DoH " + (ev.host || "") + " → " + (ev.ip || "") + "\n");
              return;
            case "resolve_fail":
              bcAppendLog("[!] не разрешил " + (ev.host || "") + " через DoH\n");
              return;
            case "baseline":
              bcAppendLog("baseline " + (ev.host || "") + " (" + (ev.ip || "") +
                          "): " + (ev.result || "?") +
                          (ev.warn ? "\n   ⚠ " + ev.warn : "") + "\n");
              return;
            case "nft_ready":
              bcAppendLog("nft-таблица готова, маркировка по dst-IP + sport-range\n");
              return;
            case "warn":
            case "error":
              bcAppendLog("[" + ev.type + "] " + (ev.msg || "") + "\n");
              return;
            case "teardown":
            case "strategy_skip":
            case "link_preflight":
            case "link_expired":
            case "best":
            case "ready":
            case "ladder":
              // silent here — surfaced by bcHandleEvent / «Итог подбора»
              return;
            case "retest_start":
              bcAppendLog("повторная проверка лучших TLS-стратегий: " + (ev.count || "?") + "\n");
              return;
            case "retest": {
              const ok = (parseInt(ev.pass, 10) || 0) > 0 && !(parseInt(ev.fail, 10) || 0) && !(parseInt(ev.flaky, 10) || 0);
              bcAppendLog("[повтор " + (ok ? "OK" : "FAIL") + "] " + ev.name + " — " + (ev.detail || "") + "\n");
              return;
            }
            case "retest_verdict":
              bcAppendLog("повторная проверка: " + bcRetestText(ev.verdict) + "\n");
              return;
            case "class":
              bcAppendLog("класс DPI (" + bcVerLabel(ev.ver) + "): " + (ev["class"] || "?") + " — " + (ev.verdict || "") + "\n");
              return;
            case "report_building":
              bcSetStatus("формирую отчёт…", true);
              return;
            case "generating":
              bcAppendLog("генерирую стратегии (level=" + (ev.level || "?") +
                          (ev.fakebin === "1" ? ", fakebin" : "") +
                          (ev.include ? ", include=" + ev.include : "") + ")…\n");
              bcSetStatus("генерирую стратегии (level=" + (ev.level || "?") + ")…", true);
              return;
            case "generated":
              bcAppendLog("сгенерировано стратегий: " + (ev.count || "?") + "\n");
              bcSetStatus("сгенерировано " + (ev.count || "?") + " стратегий, запуск воркеров…", true);
              return;
            default:
              bcAppendLog(line + "\n");
          }
        });
      }
      // Download button enabled как только есть job — отчёт-снимок CGI
      // сам отдаст с пометкой PARTIAL пока тест идёт, или полный после.
      if (BC.jobId) document.getElementById("bcDownloadBtn").disabled = false;
      if (data.status === "done" || data.status === "error" ||
          data.status === "cancelled" || data.status === "link_expired") {
        if (BC.pollTimer) { clearInterval(BC.pollTimer); BC.pollTimer = null; }
        bcSetStatus(
          data.status === "done"
            ? "готово (" + BC.counts.ok + " рабочих из " + BC.results.length + ")"
            : data.status === "link_expired"
              ? "ссылка на видео устарела (403) — замените googlevideo-ссылку и запустите заново"
              : data.status, false);
      }
    }).catch(() => {}).finally(() => { BC.pollInFlight = false; });
}

function blockcheck2Cancel(silent) {
  if (!BC.jobId) return;
  const body = new URLSearchParams(); body.set("job", BC.jobId);
  fetch("/cgi-bin/blockcheck2-cancel", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString(),
  }).then(r => r.json()).then(() => {
    if (!silent) bcSetStatus("остановлен", false);
    if (BC.pollTimer) { clearInterval(BC.pollTimer); BC.pollTimer = null; }
  }).catch(() => {});
}

function blockcheck2Download() {
  if (!BC.jobId) return;
  window.location.href = "/cgi-bin/blockcheck2-status?job=" + encodeURIComponent(BC.jobId) + "&download=1";
}

// (blockcheck2Preview removed — generated count is shown right in the
//  level dropdown labels; running gen-strategies twice was redundant.)

// ===== Blockcheck1 (DPI strategy scanner for zapret v1) =====

const BC1 = {
  inited: false,
  jobId: null,
  pollTimer: null,
  pollInFlight: false,
  offset: 0,
  results: [],
  counts: { ok: 0, fail: 0, skip: 0 },
  seenStrategies: new Set(),  // защита от двойного учёта event'а на UI
};
const BC1_JOB_KEY = "mihomo-bc1-job";

function initBlockcheck1() {
  if (!document.getElementById("bc1Domains")) return;
  // Идемпотентность: если функция уже отработала (повторный init из других
  // render-цепочек Mihomo UI), не вешать второй input-listener и не плодить
  // второй setInterval — иначе каждый event ndjson обрабатывался бы N раз
  // и счётчики пухли (наблюдаемое было 8635 при 1075 done — 2-3 параллельных таймера).
  if (BC1.inited) return;
  BC1.inited = true;

  try {
    const saved = Store.get("mihomo-bc1-domains");
    if (saved) document.getElementById("bc1Domains").value = saved;
  } catch (e) {}
  document.getElementById("bc1Domains").addEventListener("input", (e) => {
    try { Store.set("mihomo-bc1-domains", e.target.value); } catch (e2) {}
    draftSaveDebounced();
  });

  // Остальные контролы формы blockcheck — persist по id в mihomo-bc1-form:<id>.
  // Используется и в draftCollect (см. DRAFT_KEYS_RE), чтобы значения уезжали
  // на сервер вместе с остальным черновиком и переживали F5 / переоткрытие.
  const bcPersistFields = [
    "bc1Workers", "bc1Level", "bc1HardMinKb", "bc1RndRepeats", "bc1YoutubeQuality",
    "bc1TestHttp", "bc1TestTls12", "bc1TestTls13", "bc1TestQuic",
    "bc1UseFakebin",
    "bc1CustomArgs",
    "bc1CustomHttp", "bc1CustomTls12", "bc1CustomTls13", "bc1CustomQuic",
  ];
  bcPersistFields.forEach((id) => {
    const el = document.getElementById(id);
    if (!el) return;
    const key = "mihomo-bc1-form:" + id;
    try {
      const v = Store.get(key);
      if (v !== null) {
        if (el.type === "checkbox") el.checked = v === "1";
        else el.value = v;
      }
    } catch (e) {}
    const ev = el.type === "checkbox" || el.tagName === "SELECT" ? "change" : "input";
    el.addEventListener(ev, () => {
      try {
        const val = el.type === "checkbox" ? (el.checked ? "1" : "0") : el.value;
        Store.set(key, val);
      } catch (e2) {}
      draftSaveDebounced();
    });
  });

  const filter = document.getElementById("bc1FilterOk");
  if (filter) filter.addEventListener("change", bc1ApplyFilter);

  // Recover an in-flight or recently-finished job after page reload.
  let savedJob = null;
  try { savedJob = Store.get(BC1_JOB_KEY); } catch (e) {}
  if (savedJob) {
    bc1ResumeJob(savedJob);
    return;
  }
  // localStorage пуст — спрашиваем сервер «есть ли активный job?».
  // Сценарий: пользователь нажал Запустить, gen-strategies генерит ~5-10с,
  // закрыл браузер до того как client успел сделать setItem(JOB_KEY).
  // Сервер job уже создал и запустил — UI должен подобрать.
  fetch("/cgi-bin/blockcheck1-status?discover=1")
    .then(r => r.json()).then(data => {
      if (data && data.ok && data.job_id) {
        try { Store.set(BC1_JOB_KEY, data.job_id); } catch (e) {}
        bc1ResumeJob(data.job_id);
      }
    }).catch(() => {});
}

function bc1ResumeJob(jobId) {
  BC1.jobId = jobId;
  bc1SetStatus("восстановлен job " + jobId + "…", true);
  if (BC1.pollTimer) { clearInterval(BC1.pollTimer); BC1.pollTimer = null; }
  BC1.pollTimer = setInterval(blockcheck1Poll, 1000);
  blockcheck1Poll();
}

function bc1SetStatus(text, busy) {
  const el = document.getElementById("bc1Status");
  if (el) el.textContent = text;
  document.getElementById("bc1CancelBtn").disabled = !busy;
  document.getElementById("bc1StartBtn").disabled  = busy;
}

function bc1AppendLog(text) {
  if (!text) return;
  const pre = document.getElementById("bc1Log");
  if (!pre) return;
  if (pre.textContent.indexOf("(пусто") === 0) pre.textContent = "";
  pre.textContent += text;
  pre.scrollTop = pre.scrollHeight;
}

function bc1UpdateCounts() {
  document.getElementById("bc1Counts").hidden = false;
  document.getElementById("bc1CountOk").textContent   = BC1.counts.ok   + " рабочих";
  document.getElementById("bc1CountFail").textContent = BC1.counts.fail + " не сработали";
  document.getElementById("bc1CountSkip").textContent = BC1.counts.skip + " пропущено";
}

function bc1ApplyFilter() {
  const onlyOk = document.getElementById("bc1FilterOk").checked;
  document.querySelectorAll("#bc1Table tbody tr").forEach((tr) => {
    if (onlyOk && !tr.classList.contains("bc-row-ok")) tr.hidden = true;
    else tr.hidden = false;
  });
}

// Apply the filter every time we add a new row, otherwise newly-arrived
// `fail` rows would appear even when "only working" is checked.
function bc1ApplyFilterToRow(tr) {
  const onlyOk = document.getElementById("bc1FilterOk").checked;
  if (onlyOk && !tr.classList.contains("bc-row-ok")) tr.hidden = true;
}

function bc1HandleEvent(ev) {
  if (!ev || !ev.type) return;
  switch (ev.type) {
    case "start": {
      bc1SetStatus("инициализация (workers=" + (ev.workers || "?") + ")", true);
      break;
    }
    case "resolve": {
      bc1SetStatus("резолв " + (ev.host || "") + " → " + (ev.ip || ""), true);
      break;
    }
    case "resolve_fail": {
      bc1AppendLog("[resolve_fail] " + (ev.host || "") + "\n");
      break;
    }
    case "link_preflight": {
      bc1AppendLog("предпроверка ссылки " + (ev.host || "") + ": HTTP " +
                   (ev.status || "?") + "\n");
      break;
    }
    case "link_expired": {
      bc1AppendLog("⚠ " + (ev.msg ||
        "ссылка на видео устарела (403) — замените googlevideo-ссылку") + "\n");
      bc1SetStatus("ссылка на видео устарела (403)", false);
      break;
    }
    case "nft_ready": {
      bc1SetStatus("nft готов, начинаю перебор", true);
      break;
    }
    case "queue": {
      const total = parseInt(ev.total, 10) || 0;
      const bar = document.getElementById("bc1ProgressBar");
      const txt = document.getElementById("bc1ProgressText");
      document.getElementById("bc1Progress").hidden = false;
      bar.max = total;
      bar.value = 0;
      txt.textContent = "0 / " + total;
      bc1SetStatus("тестирую " + total + " стратегий", true);
      break;
    }
    case "strategy_start": {
      const cur = document.getElementById("bc1Current");
      if (cur) cur.textContent = "▶ " + (ev.name || "");
      break;
    }
    case "progress": {
      const bar = document.getElementById("bc1ProgressBar");
      const txt = document.getElementById("bc1ProgressText");
      bar.value = parseInt(ev.done, 10) || 0;
      txt.textContent = (ev.done || 0) + " / " + (ev.total || 0);
      break;
    }
    case "strategy": {
      // Дубль того же strategy-события — отбрасываем, иначе при повторной
      // обработке ndjson (F5, race fetch'ей) счётчики и таблица плодятся.
      const sig = (ev.name || "") + "|" + (ev.ts || "");
      if (BC1.seenStrategies.has(sig)) break;
      BC1.seenStrategies.add(sig);
      const pass = parseInt(ev.pass, 10) || 0;
      const fail = parseInt(ev.fail, 10) || 0;
      const skip = parseInt(ev.skip, 10) || 0;
      if (pass > 0) BC1.counts.ok++;
      else if (fail > 0 || (parseInt(ev.flaky, 10) || 0) > 0) BC1.counts.fail++;
      else BC1.counts.skip++;
      BC1.results.push(ev);
      bc1RenderResultsRow(ev);
      bc1UpdateCounts();
      // Recompute combined-from-best whenever a new row arrives.
      // Throttle: при потоке strategy-событий перестраивать DOM на каждый кадр
      // дорого; склеиваем до 250мс через requestAnimationFrame.
      if (pass > 0) {
        try { bc1CombinedRefreshThrottled(); } catch (e) {}
      }
      // Custom-test inline result widget: this row came from the user's
      // "test one strategy" button — show pass/fail right next to it.
      if (BC1.lastCustomTag && ev.name === BC1.lastCustomTag) {
        const cr = document.getElementById("bc1CustomResult");
        if (cr) {
          if (pass > 0) {
            cr.textContent = "✓ pass=" + pass + " · " + (ev.detail || "");
            cr.className = "bc-custom-result ok";
          } else {
            cr.textContent = "✗ fail=" + (ev.fail || 0) + " · " + (ev.detail || "");
            cr.className = "bc-custom-result fail";
          }
        }
        BC1.lastCustomTag = null;
      }
      break;
    }
    case "strategy_skip": {
      BC1.counts.skip++;
      bc1UpdateCounts();
      break;
    }
    case "warn":
    case "error":
      bc1AppendLog("[" + ev.type + "] " + (ev.msg || "") + "\n");
      if (ev.type === "error") bc1SetStatus("ошибка: " + (ev.msg || ""), false);
      break;
    case "end": {
      bc1SetStatus("готово (" + BC1.counts.ok + " рабочих из " + BC1.results.length + ")", false);
      document.getElementById("bc1DownloadBtn").disabled = false;
      const cur = document.getElementById("bc1Current");
      if (cur) cur.textContent = "";
      if (BC1.pollTimer) { clearInterval(BC1.pollTimer); BC1.pollTimer = null; }
      // Финальный refresh без throttle — гарантируем что combined-блок
      // отрисовал ВСЕ найденные комбинации, а не последний промежуточный кадр.
      try { bc1CombinedRefresh(); } catch (e) {}
      break;
    }
  }
}

// Combined-from-best: TLS is the backbone. Emit one combined row per unique
// working TLS strategy; spread found HTTP and QUIC strategies across those rows.
// This avoids the old 60-row cap and the huge http x tls x quic cross-product.

// Throttle bc1CombinedRefresh — при потоке strategy-событий перестраивать DOM
// на каждое срабатывает дорого. RAF-coalescing склеивает в один кадр.
let _bc1CombinedRAF = null;
function bc1CombinedRefreshThrottled() {
  if (_bc1CombinedRAF != null) return;
  _bc1CombinedRAF = (window.requestAnimationFrame || function(cb){ return setTimeout(cb, 16); })(() => {
    _bc1CombinedRAF = null;
    try { bc1CombinedRefresh(); } catch (e) {}
  });
}

function bc1CombinedRefresh() {
  const box  = document.getElementById("bc1CombinedBox");
  const list = document.getElementById("bc1CombinedList");
  if (!box || !list) return;
  const wins = BC1.results.filter(r => (parseInt(r.pass, 10) || 0) > 0);
  const https = wins.filter(r => r.proto === "http");
  const tlss  = wins.filter(r => r.proto === "tls" || r.proto === "tls12" || r.proto === "tls13");
  // De-dupe by args (in case the same args got reported twice).
  const dedup = arr => {
    const seen = new Set(); const out = [];
    for (const r of arr) { if (!seen.has(r.args)) { seen.add(r.args); out.push(r); } }
    return out;
  };
  const H = dedup(https);
  const T = dedup(tlss);
  const realQ = dedup(wins.filter(r => r.proto === "quic"));
  if (!H.length && !T.length) { box.hidden = true; return; }
  const HH = bcSpreadOptions(H, "bc1-http");
  const TT = bcSpreadOptions(T, "bc1-tls");
  const QQ = bcSpreadOptions(realQ, "bc1-quic");
  const base = TT.length ? TT : (HH.length ? HH : QQ);
  const variants = [];
  for (let i = 0; i < base.length; i++) {
    const t = TT.length ? base[i] : null;
    const h = TT.length ? bcPickOption(HH, i) : (base[i].proto === "http" ? base[i] : null);
    const q = TT.length ? bcPickOption(QQ, i) : (base[i].proto === "quic" ? base[i] : bcPickOption(QQ, i));
    const parts = [];
    if (h && h.args) parts.push(h.args);
    if (t && t.args) parts.push(t.args);
    if (q && q.args) parts.push(q.args);
    if (!parts.length) continue;
    variants.push({
      combined: parts.join(" --new "),
      tag: [
        h && h.args ? "HTTP=" + h.name : "—",
        t && t.args ? "TLS="  + t.name : "—",
        q && q.args ? "QUIC=" + q.name : "—"
      ].join(", "),
    });
  }

  if (variants.length === 0) { box.hidden = true; return; }
  box.hidden = false;

  // Render. We rebuild fully each time — combined-from-best is small.
  list.innerHTML = "";
  for (const v of variants) {
    const row = document.createElement("div");
    row.className = "bc-combined-row";
    const argsAttr = v.combined.replace(/"/g, "&quot;");
    row.innerHTML =
      `<div class="bc-combined-tag">${escapeAttr(v.tag)}</div>` +
      `<textarea class="bc-combined-args" readonly rows="2">${escapeAttr(v.combined)}</textarea>` +
      `<div class="bc-combined-row-actions">` +
        `<button type="button" class="primary" title="Применить: добавить новую строку ZAPRET_CMD на вкладке ZAPRET с этими аргументами (затем сохранить и применить команды MikroTik)" data-args="${argsAttr}" onclick="bc1CombinedApplyOne(this)">→ ZAPRET_CMD</button>` +
        `<button type="button" data-args="${argsAttr}" onclick="bc1CombinedCopyOne(this)">⧉</button>` +
      `</div>`;
    list.appendChild(row);
  }
  document.getElementById("bc1CombinedSummary").textContent =
    "— " + variants.length + " вариант(ов): база TLS " + T.length + ", HTTP " + H.length + ", QUIC " + realQ.length;
}

function bc1CombinedCopyOne(btn) {
  const args = btn.dataset.args || "";
  if (!args) return;
  bc1CopyFallback(args, () => {
    const o = btn.textContent;
    btn.textContent = "✓";
    setTimeout(() => { btn.textContent = o; }, 1200);
  });
}
function bc1CombinedApplyOne(btn) {
  const args = btn.dataset.args || "";
  const fake = document.createElement("button");
  fake.dataset.args = args;
  fake.dataset.name = "combined";
  bc1ApplyStrategy(fake);
}

function bc1RenderResultsRow(ev) {
  const table = document.getElementById("bc1Table");
  const tbox  = document.getElementById("bc1TableBox");
  if (tbox) tbox.hidden = false;
  const tbody = table.querySelector("tbody");
  const tr = document.createElement("tr");
  const pass = parseInt(ev.pass, 10) || 0;
  if (pass > 0) tr.classList.add("bc-row-ok");
  else if ((parseInt(ev.fail, 10) || 0) > 0 || (parseInt(ev.flaky, 10) || 0) > 0) tr.classList.add("bc-row-fail");
  const args = ev.args || "";
  // Every row gets a copy button so users can grab strategies that didn't
  // pass too (sometimes they want to compare or tweak). Apply button only
  // for working ones — applying a failing strategy makes no sense.
  const argsAttr = escapeAttr(args);
  const nameAttr = escapeAttr(ev.name || "");
  const copyBtn  = args ? `<button type="button" class="ghost" title="Скопировать аргументы стратегии в буфер обмена" onclick="bc1CopyStrategy(this)" data-args="${argsAttr}">⧉</button>` : "";
  const applyBtn = pass > 0 && args ? `<button type="button" class="ghost" title="Применить: добавить новую строку ZAPRET_CMD на вкладке ZAPRET с этими аргументами (затем сохранить и применить команды MikroTik)" onclick="bc1ApplyStrategy(this)" data-args="${argsAttr}" data-name="${nameAttr}">→ ZAPRET_CMD</button>` : "";
  tr.innerHTML =
    `<td><code title="${argsAttr}">${escapeAttr(ev.name || "")}</code></td>` +
    `<td>${escapeAttr(ev.proto || "")}</td>` +
    `<td>${pass}</td>` +
    `<td>${ev.fail || 0}</td>` +
    `<td>${ev.skip || 0}</td>` +
    `<td><small>${escapeAttr(ev.detail || "")}</small></td>` +
    `<td class="bc-row-actions">${copyBtn}${applyBtn}</td>`;
  tr.dataset.pass = String(pass);
  // Insert in sorted position (PASS DESC). Linear walk; fine even at 1000+ rows.
  const tbody2 = tbody;
  let inserted = false;
  for (const existing of tbody2.children) {
    const ep = parseInt(existing.dataset.pass || "0", 10);
    if (pass > ep) {
      tbody2.insertBefore(tr, existing);
      inserted = true;
      break;
    }
  }
  if (!inserted) tbody2.appendChild(tr);
  bc1ApplyFilterToRow(tr);
}

// Copy strategy args to clipboard. Fallback path covers ancient browsers
// and the not-uncommon case of HTTP origin (clipboard API requires
// secure context).
function bc1CopyStrategy(btn) {
  const args = btn.dataset.args || "";
  if (!args) return;
  const ok = () => {
    const orig = btn.textContent;
    btn.textContent = "✓";
    setTimeout(() => { btn.textContent = orig; }, 1200);
  };
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(args).then(ok).catch(() => bc1CopyFallback(args, ok));
  } else {
    bc1CopyFallback(args, ok);
  }
}
function bc1CopyFallback(text, onDone) {
  const ta = document.createElement("textarea");
  ta.value = text;
  ta.style.position = "fixed";
  ta.style.left = "-9999px";
  document.body.appendChild(ta);
  ta.select();
  try { document.execCommand("copy"); if (onDone) onDone(); }
  catch (e) { window.prompt("Скопируй вручную:", text); }
  document.body.removeChild(ta);
}

// blockcheck → DPI handoff. blockcheck UI lives on /tools; ZAPRET_CMD rows
// live on /dpi. Plain navigation drops the strategy args; we persist them
// in localStorage under a fixed key and the /dpi page picks them up on load.
const BC1_PENDING_KEY = "mihomo-bc1-pending-zapret";

function bc1ApplyStrategy(btn) {
  const args = btn.dataset.args || "";
  const name = btn.dataset.name || "strategy";
  if (!args) return;

  if (location.pathname.endsWith("/dpi") || document.getElementById("zapret")) {
    // Same page — apply immediately.
    bc1InsertZapretRow(args, name);
    return;
  }
  // Cross-page: stash and navigate. Pickup happens on the dpi page load
  // (see bc1ConsumePendingZapret below).
  try {
    Store.set(BC1_PENDING_KEY, JSON.stringify({ args, name, ts: Date.now() }));
  } catch (e) {}
  location.href = "/cgi-bin/index?p=dpi#zapret";
}

function bc1InsertZapretRow(args, name) {
  if (typeof addRow !== "function") return;
  // Click-add then locate the just-added row deterministically via dataset.
  const before = new Set([...document.querySelectorAll('#zapret .env-row')].map(r => r));
  addRow("zapret", "ZAPRET_CMD", false);
  // Find the freshly inserted row.
  let target = null;
  for (const r of document.querySelectorAll('#zapret .env-row')) {
    if (!before.has(r)) { target = r; break; }
  }
  if (!target) target = document.querySelector('#zapret .env-row:last-child');
  if (!target) return;
  const input = target.querySelector('.dpi-cmd') || target.querySelector('input[name^="ZAPRET_CMD"]:not([name$="_PACKETS"])');
  if (!input) return;
  input.value = args;
  input.dispatchEvent(new Event("input",  { bubbles: true }));
  input.dispatchEvent(new Event("change", { bubbles: true }));
  input.scrollIntoView({ behavior: "smooth", block: "center" });
  input.focus();
  // Friendly toast (or fallback alert if no toast helper).
  if (typeof showToast === "function") {
    showToast("Стратегия «" + name + "» добавлена в ZAPRET_CMD. Сохраните, чтобы применить.");
  }
}

// Run on /dpi page load to consume a pending blockcheck handoff.
function bc1ConsumePendingZapret() {
  let raw = null;
  try { raw = Store.get(BC1_PENDING_KEY); } catch (e) {}
  if (!raw) return;
  try { Store.remove(BC1_PENDING_KEY); } catch (e) {}
  let payload;
  try { payload = JSON.parse(raw); } catch (e) { return; }
  if (!payload || !payload.args) return;
  // Ignore stale handoffs (>5 minutes) — user probably gave up.
  if (payload.ts && Date.now() - payload.ts > 5 * 60 * 1000) return;
  // Defer slightly so the rest of /dpi DOM/JS is ready (env restore, etc).
  setTimeout(() => bc1InsertZapretRow(payload.args, payload.name || "strategy"), 100);
}
// Auto-run on /dpi page load.
if (typeof window !== "undefined") {
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", () => {
      if (document.getElementById("zapret")) bc1ConsumePendingZapret();
    });
  } else if (document.getElementById("zapret")) {
    bc1ConsumePendingZapret();
  }
}

function bc1Decode(b64) {
  if (!b64) return "";
  try {
    const bin = atob(b64);
    // We expect ASCII/UTF-8 from runner; pass through as-is.
    try { return decodeURIComponent(escape(bin)); } catch (e) { return bin; }
  } catch (e) { return ""; }
}

function bc1FormValues() {
  const tests = [];
  if (document.getElementById("bc1TestHttp").checked)  tests.push("http");
  if (document.getElementById("bc1TestTls12").checked) tests.push("tls12");
  if (document.getElementById("bc1TestTls13").checked) tests.push("tls13");
  if (document.getElementById("bc1TestQuic").checked)  tests.push("quic");
  const fb = document.getElementById("bc1UseFakebin");
  return {
    domains:     checkerDomainsValue("bc1Domains"),
    workers:     parseInt(document.getElementById("bc1Workers").value, 10) || 8,
    level:       document.getElementById("bc1Level").value,
    fakebin:     fb && fb.checked ? "1" : "0",
    // Per-domain body-gate: triggered automatically when a domain line
    // contains a path (e.g. `rutracker.org/forum`). The min-KB field
    // here applies to all such domains in this run.
    hard_min_kb: parseInt(document.getElementById("bc1HardMinKb").value, 10) || 16,
    rnd_repeats: parseInt(document.getElementById("bc1RndRepeats").value, 10) || 2,
    youtube_quality: document.getElementById("bc1YoutubeQuality").value,
    tests:       tests,
  };
}

// "Test custom strategy" — wraps a single user-supplied nfqws args line in a
// 1-line strategies file and starts a normal blockcheck job with workers=1.
// The job goes through the same runner/probe pipeline as a regular run, so
// results land in the table next to the others. We emit proto=combined so
// the runner exercises the strategy against every test-type the user
// checked (HTTP / TLS 1.2 / TLS 1.3 / QUIC).
function blockcheck1Custom() {
  const args = (document.getElementById("bc1CustomArgs").value || "").trim();
  const v    = bc1FormValues();
  if (!args) { alert("Введите аргументы nfqws"); return; }
  if (!v.domains) { alert("Укажите хотя бы один домен (поле выше)."); return; }
  const tests = [];
  if (document.getElementById("bc1CustomHttp").checked)  tests.push("http");
  if (document.getElementById("bc1CustomTls12").checked) tests.push("tls12");
  if (document.getElementById("bc1CustomTls13").checked) tests.push("tls13");
  if (document.getElementById("bc1CustomQuic")  && document.getElementById("bc1CustomQuic").checked)  tests.push("quic");
  if (!tests.length) { alert("Выберите хотя бы один протокол."); return; }

  if (BC1.jobId && document.getElementById("bc1CancelBtn").disabled === false) {
    alert("Сейчас идёт подбор стратегий. Сначала остановите его кнопкой «Остановить», потом запустите custom-тест.");
    return;
  }
  // NB: deliberately NOT wiping BC1.results / counts / table / combined box —
  // a custom-test should *append* to whatever the user already scanned.
  // Only the offset is reset so we read this job's ndjson from the start.
  BC1.offset = 0;
  // Tag this run's strategy so the strategy-event handler can recognise it
  // as custom and update the inline result widget.
  const customTag = "custom_" + Date.now();
  BC1.lastCustomTag = customTag;
  const cr = document.getElementById("bc1CustomResult");
  if (cr) {
    cr.textContent = "(тестирую " + tests.join("/") + "…)";
    cr.className = "bc-custom-result running";
  }
  bc1SetStatus("отправка custom-теста…", true);

  // Synthesise one strategies.list line: NAME|PROTO|ARGS. proto=combined
  // means run.sh will dispatch this strategy against every enabled test
  // type (http / tls12 / tls13).
  const line = customTag + "|combined|" + args + "\n";
  const body = new URLSearchParams();
  body.set("domains_b64",    btoa(unescape(encodeURIComponent(v.domains))));
  body.set("workers",        "1");
  body.set("tests",          tests.join(","));
  body.set("strategies_b64", btoa(unescape(encodeURIComponent(line))));
  // level is ignored when strategies_b64 is set, but send it for completeness
  body.set("level",          v.level);
  body.set("hard_min_kb",    String(v.hard_min_kb));
  body.set("rnd_repeats",    String(v.rnd_repeats));
  body.set("youtube_quality", v.youtube_quality);

  fetch("/cgi-bin/blockcheck1", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString(),
  }).then(r => r.json()).then(data => {
    if (!data.ok) {
      bc1SetStatus("ошибка: " + bc1Decode(data.error_b64), false);
      BC1.jobId = null;
      return;
    }
    BC1.jobId = data.job_id;
    try { Store.set(BC1_JOB_KEY, BC1.jobId); } catch (e) {}
    bc1SetStatus("custom-test запущен, job " + BC1.jobId, true);
    BC1.pollTimer = setInterval(blockcheck1Poll, 500);
    blockcheck1Poll();
  }).catch(err => {
    bc1SetStatus("ошибка запуска: " + err, false);
    BC1.jobId = null;
  });
}

function blockcheck1Start() {
  if (BC1.jobId && document.getElementById("bc1CancelBtn").disabled === false) {
    if (!window.confirm("Уже запущен job " + BC1.jobId + ". Остановить и запустить новый?")) return;
    blockcheck1Cancel(true);
  }
  const v = bc1FormValues();
  if (!v.domains) { alert("Укажите хотя бы один домен."); return; }
  if (!v.tests.length) { alert("Выберите хотя бы один тип теста."); return; }

  // Reset UI + останавливаем фоновое опрашивание прошлого job'а на всякий —
  // иначе оно может дописать в UI события, пока новый job ещё не стартовал.
  if (BC1.pollTimer) { clearInterval(BC1.pollTimer); BC1.pollTimer = null; }
  BC1.jobId = null;
  BC1.pollInFlight = false;
  BC1.results = [];
  BC1.offset = 0;
  BC1.counts = { ok: 0, fail: 0, skip: 0 };
  BC1.seenStrategies = new Set();
  document.getElementById("bc1Log").textContent = "";
  document.getElementById("bc1Table").querySelector("tbody").innerHTML = "";
  const _tbox = document.getElementById("bc1TableBox");
  if (_tbox) _tbox.hidden = true;
  document.getElementById("bc1Counts").hidden = true;
  document.getElementById("bc1Progress").hidden = true;
  document.getElementById("bc1Current").textContent = "";
  document.getElementById("bc1DownloadBtn").disabled = true;
  const cb = document.getElementById("bc1CombinedBox");
  if (cb) cb.hidden = true;
  bc1SetStatus("отправка запроса…", true);

  const body = new URLSearchParams();
  body.set("domains_b64", btoa(unescape(encodeURIComponent(v.domains))));
  body.set("workers", String(v.workers));
  body.set("tests", v.tests.join(","));
  body.set("level",       v.level);
  body.set("fakebin",     v.fakebin);
  body.set("hard_min_kb", String(v.hard_min_kb));
  body.set("rnd_repeats", String(v.rnd_repeats));
  body.set("youtube_quality", v.youtube_quality);

  fetch("/cgi-bin/blockcheck1", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString(),
  }).then(r => r.json()).then(data => {
    if (!data.ok) {
      bc1SetStatus("ошибка: " + bc1Decode(data.error_b64), false);
      try { Store.remove(BC1_JOB_KEY); } catch (e) {}
      BC1.jobId = null;
      return;
    }
    BC1.jobId = data.job_id;
    try { Store.set(BC1_JOB_KEY, BC1.jobId); } catch (e) {}
    bc1SetStatus("запущен job " + BC1.jobId, true);
    BC1.pollTimer = setInterval(blockcheck1Poll, 700);
    blockcheck1Poll();
  }).catch(err => {
    bc1SetStatus("ошибка запуска: " + err, false);
    BC1.jobId = null;
    try { Store.remove(BC1_JOB_KEY); } catch (e) {}
  });
}

function blockcheck1Poll() {
  if (!BC1.jobId) return;
  // Не запускать второй fetch если предыдущий ещё в полёте — иначе при
  // тормозящем сервере очередь fetch'ей растёт, страница виснет.
  if (BC1.pollInFlight) return;
  BC1.pollInFlight = true;
  fetch("/cgi-bin/blockcheck1-status?job=" + encodeURIComponent(BC1.jobId) + "&offset=" + BC1.offset)
    .then(r => r.json()).then(data => {
      if (!data.ok) {
        // Job dir gone (server restart, manual cleanup) → reset.
        if (BC1.pollTimer) { clearInterval(BC1.pollTimer); BC1.pollTimer = null; }
        bc1SetStatus("job недоступен: " + (data.error || ""), false);
        BC1.jobId = null;
        try { Store.remove(BC1_JOB_KEY); } catch (e) {}
        return;
      }
      BC1.offset = data.offset;
      const tail = bc1Decode(data.log_b64);
      if (tail) {
        tail.split("\n").forEach(line => {
          line = line.trim();
          if (!line || line[0] !== "{") return;
          let ev;
          try { ev = JSON.parse(line); } catch (e) { return; }
          bc1HandleEvent(ev);
          // Show only meaningful events in the log pane — the table and
          // progress bar already convey the rest. Without this filter the
          // log is a wall of `progress` / `strategy_start` noise.
          if (!ev.type) return;
          switch (ev.type) {
            case "progress":
            case "strategy_start":
              return;
            case "strategy":
              // Only surface working strategies in the log; failed ones
              // live in the table.
              if ((parseInt(ev.pass, 10) || 0) > 0) {
                bc1AppendLog("[OK] " + ev.name + " (" + ev.proto + ") — " +
                            (ev.detail || "") + "\n");
              }
              return;
            case "start":
              bc1AppendLog("=== blockcheck1 начат: workers=" + (ev.workers || "?") +
                          " tests=" + (ev.tests || "?") + " ===\n");
              return;
            case "end":
              bc1AppendLog("=== blockcheck1 завершён ===\n");
              return;
            case "queue":
              bc1AppendLog("В очереди: " + (ev.total || "?") + " стратегий\n");
              return;
            case "resolve":
              bc1AppendLog("DoH " + (ev.host || "") + " → " + (ev.ip || "") + "\n");
              return;
            case "resolve_fail":
              bc1AppendLog("[!] не разрешил " + (ev.host || "") + " через DoH\n");
              return;
            case "baseline":
              bc1AppendLog("baseline " + (ev.host || "") + " (" + (ev.ip || "") +
                          "): " + (ev.result || "?") +
                          (ev.warn ? "\n   ⚠ " + ev.warn : "") + "\n");
              return;
            case "nft_ready":
              bc1AppendLog("nft-таблица готова, маркировка по dst-IP + sport-range\n");
              return;
            case "warn":
            case "error":
              bc1AppendLog("[" + ev.type + "] " + (ev.msg || "") + "\n");
              return;
            case "teardown":
            case "best":
            case "ready":
            case "strategy_skip":
            case "link_preflight":
            case "link_expired":
              // silent here — surfaced by bc1HandleEvent above
              return;
            case "report_building":
              bc1SetStatus("формирую отчёт…", true);
              return;
            case "generating":
              bc1AppendLog("генерирую стратегии (level=" + (ev.level || "?") +
                          (ev.fakebin === "1" ? ", fakebin" : "") +
                          (ev.include ? ", include=" + ev.include : "") + ")…\n");
              bc1SetStatus("генерирую стратегии (level=" + (ev.level || "?") + ")…", true);
              return;
            case "generated":
              bc1AppendLog("сгенерировано стратегий: " + (ev.count || "?") + "\n");
              bc1SetStatus("сгенерировано " + (ev.count || "?") + " стратегий, запуск воркеров…", true);
              return;
            default:
              bc1AppendLog(line + "\n");
          }
        });
      }
      // Download button enabled как только есть job — отчёт-снимок CGI
      // сам отдаст с пометкой PARTIAL пока тест идёт, или полный после.
      if (BC1.jobId) document.getElementById("bc1DownloadBtn").disabled = false;
      if (data.status === "done" || data.status === "error" ||
          data.status === "cancelled" || data.status === "link_expired") {
        if (BC1.pollTimer) { clearInterval(BC1.pollTimer); BC1.pollTimer = null; }
        bc1SetStatus(
          data.status === "done"
            ? "готово (" + BC1.counts.ok + " рабочих из " + BC1.results.length + ")"
            : data.status === "link_expired"
              ? "ссылка на видео устарела (403) — замените googlevideo-ссылку и запустите заново"
              : data.status, false);
      }
    }).catch(() => {}).finally(() => { BC1.pollInFlight = false; });
}

function blockcheck1Cancel(silent) {
  if (!BC1.jobId) return;
  const body = new URLSearchParams(); body.set("job", BC1.jobId);
  fetch("/cgi-bin/blockcheck1-cancel", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString(),
  }).then(r => r.json()).then(() => {
    if (!silent) bc1SetStatus("остановлен", false);
    if (BC1.pollTimer) { clearInterval(BC1.pollTimer); BC1.pollTimer = null; }
  }).catch(() => {});
}

function blockcheck1Download() {
  if (!BC1.jobId) return;
  window.location.href = "/cgi-bin/blockcheck1-status?job=" + encodeURIComponent(BC1.jobId) + "&download=1";
}

// ===== ByeDPI Check =====
const BDC_JOB_KEY = "mihomo-bdc-job";
const BDC = { jobId: null, offset: 0, pollTimer: null, pollInFlight: false, results: [], counts: { ok: 0, fail: 0, skip: 0 }, seenStrategies: new Set(), lastCustomTag: null };

function initByedpiCheck() {
  if (!document.getElementById("bdcDomains")) return;
  const saved = Store.get("mihomo-bdc-domains");
  if (saved) document.getElementById("bdcDomains").value = saved;
  document.getElementById("bdcDomains").addEventListener("input", (e) => {
    try { Store.set("mihomo-bdc-domains", e.target.value); draftSaveDebounced(); } catch (e2) {}
  });
  ["bdcWorkers","bdcLevel","bdcHardMinKb","bdcRndRepeats","bdcYoutubeQuality","bdcTestHttp","bdcTestTls12","bdcTestTls13","bdcTestQuic","bdcUseFakebin","bdcCustomArgs","bdcCustomHttp","bdcCustomTls12","bdcCustomTls13","bdcCustomQuic"].forEach((id) => {
    const el = document.getElementById(id); if (!el) return;
    const key = "mihomo-bdc-form:" + id;
    const val = Store.get(key);
    if (val !== null) { if (el.type === "checkbox") el.checked = val === "1"; else el.value = val; }
    const save = () => { try { Store.set(key, el.type === "checkbox" ? (el.checked ? "1" : "0") : el.value); draftSaveDebounced(); } catch (e) {} };
    el.addEventListener("change", save);
    el.addEventListener("input", () => { if (el.type !== "checkbox") save(); });
  });
  const filter = document.getElementById("bdcFilterOk");
  if (filter) filter.addEventListener("change", bdcApplyFilter);
  const savedJob = Store.get(BDC_JOB_KEY);
  if (savedJob) bdcResumeJob(savedJob);
  fetch("/cgi-bin/byedpi-check-status?discover=1").then(r => r.json()).then(data => {
    if (data && data.ok && data.job_id && data.job_id !== savedJob) bdcResumeJob(data.job_id);
  }).catch(() => {});
}

function bdcResumeJob(jobId) {
  BDC.jobId = jobId; BDC.offset = 0;
  bdcSetStatus("восстановлен job " + jobId + "…", true);
  if (BDC.pollTimer) clearInterval(BDC.pollTimer);
  BDC.pollTimer = setInterval(byedpiCheckPoll, 1000);
  byedpiCheckPoll();
}

function bdcSetStatus(text, busy) {
  const el = document.getElementById("bdcStatus"); if (el) el.textContent = text;
  document.getElementById("bdcCancelBtn").disabled = !busy;
  document.getElementById("bdcStartBtn").disabled = busy;
}

function bdcAppendLog(text) {
  const pre = document.getElementById("bdcLog"); if (!pre) return;
  if (pre.textContent.startsWith("(")) pre.textContent = "";
  pre.textContent += text;
  pre.scrollTop = pre.scrollHeight;
}

function bdcUpdateCounts() {
  document.getElementById("bdcCounts").hidden = false;
  document.getElementById("bdcCountOk").textContent = BDC.counts.ok + " рабочих";
  document.getElementById("bdcCountFail").textContent = BDC.counts.fail + " не сработали";
  document.getElementById("bdcCountSkip").textContent = BDC.counts.skip + " пропущено";
}

function bdcApplyFilter() { document.querySelectorAll("#bdcTable tbody tr").forEach(bdcApplyFilterToRow); }
function bdcApplyFilterToRow(tr) {
  const onlyOk = document.getElementById("bdcFilterOk").checked;
  tr.hidden = onlyOk && tr.dataset.ok !== "1";
}

function bdcHandleEvent(ev) {
  if (!ev || !ev.type) return;
  switch (ev.type) {
    case "start": {
      bdcSetStatus("инициализация (workers=" + (ev.workers || "?") + ")", true);
      bdcAppendLog("=== ByeDPI Check начат: workers=" + (ev.workers || "?") + " tests=" + (ev.tests || "?") + " ===\n");
      break;
    }
    case "resolve": {
      bdcSetStatus("резолв " + (ev.host || "") + " → " + (ev.ip || ""), true);
      bdcAppendLog("DoH " + (ev.host || "") + " → " + (ev.ip || "") + "\n");
      break;
    }
    case "resolve_fail": {
      bdcAppendLog("[resolve_fail] " + (ev.host || "") + "\n");
      break;
    }
    case "link_preflight": {
      bdcAppendLog("предпроверка ссылки " + (ev.host || "") + ": HTTP " +
                   (ev.status || "?") + "\n");
      break;
    }
    case "link_expired": {
      bdcAppendLog("⚠ " + (ev.msg ||
        "ссылка на видео устарела (403) — замените googlevideo-ссылку") + "\n");
      bdcSetStatus("ссылка на видео устарела (403)", false);
      break;
    }
    case "nft_ready": {
      bdcAppendLog("nft/hs5t готовы, начинаю перебор\n");
      break;
    }
    case "generating": {
      bdcAppendLog("генерирую стратегии (level=" + (ev.level || "?") + ")\n");
      bdcSetStatus("генерирую стратегии…", true);
      break;
    }
    case "generated": {
      bdcAppendLog("сгенерировано стратегий: " + (ev.count || "?") + "\n");
      bdcSetStatus("запуск воркеров…", true);
      break;
    }
    case "runner_start": {
      bdcAppendLog("runner стартует: " + (ev.cmd || "") + "\n");
      bdcSetStatus("runner стартует…", true);
      break;
    }
    case "queue": {
      const total = parseInt(ev.total || "0", 10) || 0;
      const bar = document.getElementById("bdcProgressBar");
      document.getElementById("bdcProgress").hidden = false;
      if (bar) { bar.max = total; bar.value = 0; }
      document.getElementById("bdcProgressText").textContent = "0 / " + (ev.total || "?");
      bdcSetStatus("тестирую " + (ev.total || "?") + " стратегий", true);
      bdcAppendLog("В очереди: " + (ev.total || "?") + " стратегий\n");
      break;
    }
    case "progress": {
      const done = parseInt(ev.done || "0", 10), total = parseInt(ev.total || "0", 10);
      const bar = document.getElementById("bdcProgressBar");
      if (bar && total) { bar.max = total; bar.value = done; }
      document.getElementById("bdcProgressText").textContent = done + " / " + total;
      bdcSetStatus("тестирую " + done + " / " + total, true);
      break;
    }
    case "strategy_start": {
      const cur = document.getElementById("bdcCurrent");
      if (cur) cur.textContent = "▶ " + (ev.name || "");
      break;
    }
    case "strategy": {
      bdcRenderResultsRow(ev); bdcUpdateCounts(); bdcCombinedRefresh();
      if (BDC.lastCustomTag && ev.name === BDC.lastCustomTag) {
        const cr = document.getElementById("bdcCustomResult");
        if (cr) {
          const pass = parseInt(ev.pass, 10) || 0;
          const ok = pass > 0;
          if (ok) {
            cr.textContent = "✓ pass=" + pass + " · " + (ev.detail || "");
            cr.className = "bc-custom-result ok";
          } else {
            cr.textContent = "✗ fail=" + (ev.fail || 0) + " · " + (ev.detail || "");
            cr.className = "bc-custom-result fail";
          }
        }
        BDC.lastCustomTag = null;
      }
      if ((parseInt(ev.pass, 10) || 0) > 0) {
        bdcAppendLog("[OK] " + (ev.name || "") + " (" + (ev.proto || "") + ") — " +
                     (ev.detail || "") + "\n");
      }
      break;
    }
    case "strategy_skip": {
      BDC.counts.skip++; bdcUpdateCounts();
      if (BDC.lastCustomTag && ev.name === BDC.lastCustomTag) {
        const cr = document.getElementById("bdcCustomResult");
        if (cr) {
          cr.textContent = "skip: " + (ev.reason || "strategy skipped");
          cr.title = ev.args || "";
          cr.className = "bc-custom-result fail";
        }
        BDC.lastCustomTag = null;
      }
      break;
    }
    case "error": {
      const extra = ev.runner_tail || ev.syntax_tail || ev.byedpi_tail || ev.diag || "";
      bdcAppendLog("[error] " + (ev.msg || "") + "\n" + (extra ? extra + "\n" : ""));
      bdcSetStatus("ошибка: " + (ev.msg || ""), false);
      break;
    }
    case "end": {
      bdcSetStatus("готово (" + BDC.counts.ok + " рабочих из " + BDC.results.length + ")", false);
      document.getElementById("bdcDownloadBtn").disabled = false;
      document.getElementById("bdcCurrent").textContent = "";
      bdcAppendLog("=== ByeDPI Check завершён ===\n");
      break;
    }
  }
}

function bdcCombinedRefresh() {
  const box = document.getElementById("bdcCombinedBox"), list = document.getElementById("bdcCombinedList");
  if (!box || !list) return;
  const lines = [], seen = new Set();
  BDC.results.forEach((r) => { if (parseInt(r.pass || "0", 10) > 0 && r.args && !seen.has(r.args)) { seen.add(r.args); lines.push({ args: r.args, name: r.name || "strategy" }); } });
  if (!lines.length) { box.hidden = true; return; }
  box.hidden = false;
  list.innerHTML = lines.map((item) => {
    const a = escapeAttr(item.args);
    const n = escapeAttr(item.name);
    return `<div class="bc-combined-item"><textarea class="bc-combined-args" readonly>${a}</textarea><button type="button" class="primary" data-args="${a}" data-name="${n}" onclick="bdcApplyStrategy(this)">→ BYEDPI_CMD</button><button type="button" data-args="${a}" onclick="bdcCopyStrategy(this)">⧉</button></div>`;
  }).join("");
  document.getElementById("bdcCombinedSummary").textContent = lines.length + " вариантов";
}

function bdcRenderResultsRow(ev) {
  const table = document.getElementById("bdcTable"), tbox = document.getElementById("bdcTableBox");
  if (!table) return;
  tbox.hidden = false;
  const pass = parseInt(ev.pass || "0", 10), fail = parseInt(ev.fail || "0", 10), skip = parseInt(ev.skip || "0", 10);
  const works = pass > 0;
  const key = (ev.name || "") + "|" + (ev.args || "");
  if (BDC.seenStrategies.has(key)) return;
  BDC.seenStrategies.add(key);
  BDC.results.push(ev);
  if (works) BDC.counts.ok++; else if (fail > 0) BDC.counts.fail++; else BDC.counts.skip++;
  const args = ev.args || "", a = escapeAttr(args);
  const tr = document.createElement("tr");
  tr.dataset.ok = works ? "1" : "0";
  tr.dataset.pass = String(pass);
  const apply = works ? `<button type="button" class="ghost" data-args="${a}" onclick="bdcApplyStrategy(this)">BYEDPI_CMD</button>` : "";
  tr.innerHTML = `<td><code title="${a}">${escapeAttr(ev.name || "")}</code></td><td>${escapeAttr(ev.proto || "")}</td><td>${pass}</td><td>${fail}</td><td>${skip}</td><td><small>${escapeAttr(ev.detail || "")}</small></td><td>${args ? `<button type="button" class="ghost" data-args="${a}" onclick="bdcCopyStrategy(this)">Copy</button>${apply}` : ""}</td>`;
  const tbody2 = table.querySelector("tbody");
  let inserted = false;
  for (const existing of tbody2.children) {
    const ep = parseInt(existing.dataset.pass || "0", 10);
    if (pass > ep) { tbody2.insertBefore(tr, existing); inserted = true; break; }
  }
  if (!inserted) tbody2.appendChild(tr);
  bdcApplyFilterToRow(tr);
}

function bdcDecode(b64) { return bcDecode(b64); }
function bdcFormValues() {
  const tests = [];
  if (document.getElementById("bdcTestHttp").checked) tests.push("http");
  if (document.getElementById("bdcTestTls12").checked) tests.push("tls12");
  if (document.getElementById("bdcTestTls13").checked) tests.push("tls13");
  if (document.getElementById("bdcTestQuic").checked) tests.push("quic");
  return { domains: checkerDomainsValue("bdcDomains"), workers: parseInt(document.getElementById("bdcWorkers").value, 10) || 4, level: document.getElementById("bdcLevel").value, fakebin: document.getElementById("bdcUseFakebin").checked ? "1" : "0", hard_min_kb: parseInt(document.getElementById("bdcHardMinKb").value, 10) || 16, rnd_repeats: parseInt(document.getElementById("bdcRndRepeats").value, 10) || 2, youtube_quality: document.getElementById("bdcYoutubeQuality").value, tests };
}

function byedpiCheckCustom() {
  const args = (document.getElementById("bdcCustomArgs").value || "").trim(), v = bdcFormValues();
  if (!args) { alert("Введите аргументы byedpi"); return; }
  if (!v.domains) { alert("Укажите хотя бы один домен."); return; }
  const tests = [];
  if (document.getElementById("bdcCustomHttp").checked) tests.push("http");
  if (document.getElementById("bdcCustomTls12").checked) tests.push("tls12");
  if (document.getElementById("bdcCustomTls13").checked) tests.push("tls13");
  if (document.getElementById("bdcCustomQuic").checked) tests.push("quic");
  if (!tests.length) { alert("Выберите хотя бы один протокол."); return; }
  if (BDC.jobId && document.getElementById("bdcCancelBtn").disabled === false) { alert("Сначала остановите текущий ByeDPI Check."); return; }
  BDC.offset = 0;
  const tag = "custom_" + Date.now(); BDC.lastCustomTag = tag;
  const cr = document.getElementById("bdcCustomResult");
  if (cr) {
    cr.textContent = "(тестирую " + tests.join("/") + "…)";
    cr.className = "bc-custom-result running";
  }
  const body = new URLSearchParams();
  body.set("domains_b64", btoa(unescape(encodeURIComponent(v.domains))));
  body.set("workers", "1"); body.set("tests", tests.join(","));
  body.set("strategies_b64", btoa(unescape(encodeURIComponent(tag + "|all|" + args + "\n"))));
  body.set("level", v.level); body.set("hard_min_kb", String(v.hard_min_kb)); body.set("rnd_repeats", String(v.rnd_repeats)); body.set("youtube_quality", v.youtube_quality);
  bdcPostStart(body, "custom-test запущен");
}

function byedpiCheckStart() {
  if (BDC.jobId && document.getElementById("bdcCancelBtn").disabled === false) {
    if (!window.confirm("Уже запущен job " + BDC.jobId + ". Остановить и запустить новый?")) return;
    byedpiCheckCancel(true);
  }
  const v = bdcFormValues();
  if (!v.domains) { alert("Укажите хотя бы один домен."); return; }
  if (!v.tests.length) { alert("Выберите хотя бы один тип теста."); return; }
  if (BDC.pollTimer) { clearInterval(BDC.pollTimer); BDC.pollTimer = null; }
  BDC.jobId = null; BDC.offset = 0; BDC.results = []; BDC.counts = { ok: 0, fail: 0, skip: 0 }; BDC.seenStrategies = new Set();
  document.getElementById("bdcLog").textContent = "";
  document.getElementById("bdcTable").querySelector("tbody").innerHTML = "";
  document.getElementById("bdcTableBox").hidden = true; document.getElementById("bdcCounts").hidden = true; document.getElementById("bdcProgress").hidden = true; document.getElementById("bdcCurrent").textContent = ""; document.getElementById("bdcDownloadBtn").disabled = true; document.getElementById("bdcCombinedBox").hidden = true;
  const body = new URLSearchParams();
  body.set("domains_b64", btoa(unescape(encodeURIComponent(v.domains))));
  body.set("workers", String(v.workers)); body.set("tests", v.tests.join(",")); body.set("level", v.level); body.set("fakebin", v.fakebin); body.set("hard_min_kb", String(v.hard_min_kb)); body.set("rnd_repeats", String(v.rnd_repeats)); body.set("youtube_quality", v.youtube_quality);
  bdcPostStart(body, "запущен");
}

function bdcPostStart(body, okText) {
  bdcSetStatus("отправка запроса…", true);
  fetch("/cgi-bin/byedpi-check", { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: body.toString() })
    .then(r => r.json()).then(data => {
      if (!data.ok) { bdcSetStatus("ошибка: " + bdcDecode(data.error_b64), false); BDC.jobId = null; return; }
      BDC.jobId = data.job_id; try { Store.set(BDC_JOB_KEY, BDC.jobId); } catch (e) {}
      bdcSetStatus(okText + " job " + BDC.jobId, true);
      if (BDC.pollTimer) clearInterval(BDC.pollTimer);
      BDC.pollTimer = setInterval(byedpiCheckPoll, 700); byedpiCheckPoll();
    }).catch(err => { bdcSetStatus("ошибка запуска: " + err, false); BDC.jobId = null; });
}

function byedpiCheckPoll() {
  if (!BDC.jobId || BDC.pollInFlight) return;
  BDC.pollInFlight = true;
  fetch("/cgi-bin/byedpi-check-status?job=" + encodeURIComponent(BDC.jobId) + "&offset=" + BDC.offset)
    .then(r => r.json()).then(data => {
      BDC.pollInFlight = false;
      if (!data.ok) { bdcSetStatus("job недоступен: " + (data.error || ""), false); return; }
      BDC.offset = data.offset || BDC.offset;
      const tail = bdcDecode(data.log_b64);
      if (tail) tail.split(/\n/).forEach((line) => { if (!line.trim()) return; try { bdcHandleEvent(JSON.parse(line)); } catch (e) { bdcAppendLog(line + "\n"); } });
      if (data.status === "done" || data.status === "error" ||
          data.status === "cancelled" || data.status === "link_expired") {
        if (BDC.pollTimer) { clearInterval(BDC.pollTimer); BDC.pollTimer = null; }
        document.getElementById("bdcDownloadBtn").disabled = false;
        bdcSetStatus(
          data.status === "done" ? "готово"
          : data.status === "link_expired"
            ? "ссылка на видео устарела (403) — замените googlevideo-ссылку и запустите заново"
            : data.status, false);
      }
    }).catch(err => { BDC.pollInFlight = false; bdcSetStatus("ошибка polling: " + err, false); });
}

function byedpiCheckCancel(silent) {
  if (!BDC.jobId) return;
  fetch("/cgi-bin/byedpi-check-cancel", { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: "job=" + encodeURIComponent(BDC.jobId) })
    .finally(() => { if (BDC.pollTimer) { clearInterval(BDC.pollTimer); BDC.pollTimer = null; } if (!silent) bdcSetStatus("остановлен", false); });
}
function byedpiCheckDownload() { if (BDC.jobId) window.location.href = "/cgi-bin/byedpi-check-status?job=" + encodeURIComponent(BDC.jobId) + "&download=1"; }
function bdcCopyStrategy(btn) {
  const args = btn.dataset.args || ""; if (!args) return;
  const ok = () => { btn.textContent = "✓"; setTimeout(() => { btn.textContent = "⧉"; }, 900); };
  if (navigator.clipboard) navigator.clipboard.writeText(args).then(ok).catch(() => bcCopyFallback(args, ok)); else bcCopyFallback(args, ok);
}
function bdcApplyStrategy(btn) {
  const args = btn.dataset.args || "";
  const name = btn.dataset.name || "strategy";
  if (!args || typeof addRow !== "function") return;
  const wrap = document.getElementById("byedpi");
  if (!wrap) return;

  const before = new Set([...wrap.querySelectorAll(".env-row")].map(r => r));
  addRow("byedpi", "BYEDPI_CMD", false);

  let target = null;
  for (const r of wrap.querySelectorAll(".env-row")) {
    if (!before.has(r)) { target = r; break; }
  }
  if (!target) target = wrap.querySelector(".env-row:last-child");
  if (!target) return;

  const input = target.querySelector('.dpi-cmd') || target.querySelector('input[name^="BYEDPI_CMD"]');
  if (!input) return;
  input.value = args;
  input.dispatchEvent(new Event("input",  { bubbles: true }));
  input.dispatchEvent(new Event("change", { bubbles: true }));

  if (typeof showToast === "function") {
    showToast("Стратегия «" + name + "» добавлена в BYEDPI_CMD. Сохраните, чтобы применить.");
  }
}
function bdcCopyAllCombined(ev) { _bcCopyAllText([...document.querySelectorAll('#bdcCombinedList .bc-combined-args')].map(t => t.value).join('\n'), ev.target); }
function bdcCopyAllTable(ev) {
  const lines = [...document.querySelectorAll('#bdcTable tbody tr')].filter(tr => !tr.hidden).map(tr => {
    const cells = tr.querySelectorAll('td');
    return [...cells].slice(0, 6).map(td => td.innerText.trim()).join('\t');
  });
  _bcCopyAllText(lines.join('\n'), ev.target);
}
function bdcCopyAllLog(ev) { const pre = document.getElementById('bdcLog'); _bcCopyAllText(pre ? (pre.textContent || '') : '', ev.target); }

// (blockcheck1Preview removed — generated count is shown right in the
//  level dropdown labels; running gen-strategies twice was redundant.)

// ===== Copy-all helpers for both Blockcheck and Blockcheck1 =====

function _bcCopyAllText(text, anchorBtn) {
  if (!text) return;
  const ok = () => {
    if (!anchorBtn) return;
    const orig = anchorBtn.textContent;
    anchorBtn.textContent = "✓";
    setTimeout(() => { anchorBtn.textContent = orig; }, 1200);
  };
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).then(ok).catch(() => bcCopyFallback(text, ok));
  } else {
    bcCopyFallback(text, ok);
  }
}

function bcCopyAllCombined(ev) {
  const btn = ev && ev.target;
  const lines = [...document.querySelectorAll('#bcCombinedList .bc-combined-args')].map(t => t.value);
  _bcCopyAllText(lines.join('\n'), btn);
}
function bcCopyAllTable(ev) {
  const btn = ev && ev.target;
  const tbody = document.querySelector('#bcTable tbody');
  if (!tbody) return;
  const lines = [...tbody.querySelectorAll('tr')].filter(tr => !tr.hidden).map(tr => {
    const tds = tr.querySelectorAll('td');
    const name = (tds[0]?.textContent || '').trim();
    const proto = (tds[1]?.textContent || '').trim();
    const pass = (tds[2]?.textContent || '').trim();
    const fail = (tds[3]?.textContent || '').trim();
    const flaky = (tds[4]?.textContent || '').trim();
    const skip = (tds[5]?.textContent || '').trim();
    const det = (tds[6]?.textContent || '').trim();
    const argsBtn = tds[7]?.querySelector('button[data-args]');
    const args = argsBtn ? argsBtn.dataset.args : '';
    return `[${proto}] ${name}\n  pass=${pass} fail=${fail} flaky=${flaky} skip=${skip}\n  detail: ${det}\n  args:   ${args}`;
  });
  _bcCopyAllText(lines.join('\n\n'), btn);
}
function bcCopyAllLog(ev) {
  const btn = ev && ev.target;
  const pre = document.getElementById('bcLog');
  _bcCopyAllText(pre ? (pre.textContent || '') : '', btn);
}

function bc1CopyAllCombined(ev) {
  const btn = ev && ev.target;
  const lines = [...document.querySelectorAll('#bc1CombinedList .bc-combined-args')].map(t => t.value);
  _bcCopyAllText(lines.join('\n'), btn);
}
function bc1CopyAllTable(ev) {
  const btn = ev && ev.target;
  const tbody = document.querySelector('#bc1Table tbody');
  if (!tbody) return;
  const lines = [...tbody.querySelectorAll('tr')].filter(tr => !tr.hidden).map(tr => {
    const tds = tr.querySelectorAll('td');
    const name = (tds[0]?.textContent || '').trim();
    const proto = (tds[1]?.textContent || '').trim();
    const pass = (tds[2]?.textContent || '').trim();
    const fail = (tds[3]?.textContent || '').trim();
    const skip = (tds[4]?.textContent || '').trim();
    const det = (tds[5]?.textContent || '').trim();
    const argsBtn = tds[6]?.querySelector('button[data-args]');
    const args = argsBtn ? argsBtn.dataset.args : '';
    return `[${proto}] ${name}\n  pass=${pass} fail=${fail} skip=${skip}\n  detail: ${det}\n  args:   ${args}`;
  });
  _bcCopyAllText(lines.join('\n\n'), btn);
}
function bc1CopyAllLog(ev) {
  const btn = ev && ev.target;
  const pre = document.getElementById('bc1Log');
  _bcCopyAllText(pre ? (pre.textContent || '') : '', btn);
}

const TOOL_HTTP_DEFAULT_HEADERS = ["user-agent", "x-hwid", "x-device-model", "x-device-os", "x-ver-os"];

function toolHttpHeaderSync(editor) {
  const hidden = document.getElementById("toolHttpHeaders");
  if (!hidden) return;
  const items = [];
  editor.querySelectorAll(".headers-row").forEach((row) => {
    const key = row.querySelector(".headers-key").value.trim();
    const value = row.querySelector(".headers-value").value.trim();
    if (key) items.push(key + "=" + value);
  });
  hidden.value = items.join("#");
  toolSaveInput(hidden);
}

function toolHttpAddHeaderRow(editor, key, value) {
  const row = document.createElement("div");
  row.className = "headers-row";
  row.innerHTML = `<input class="headers-key" value="${escapeAttr(key)}" placeholder="Header"><input class="headers-value" value="${escapeAttr(value)}" placeholder="value"><button type="button">Удалить</button>`;
  editor.querySelector(".headers-rows").appendChild(row);
  row.querySelectorAll("input").forEach((input) => input.addEventListener("input", () => toolHttpHeaderSync(editor)));
  row.querySelector("button").addEventListener("click", () => { row.remove(); toolHttpHeaderSync(editor); });
}

function toolHttpInit() {
  const editor = document.querySelector("[data-http-headers]");
  if (editor && editor.dataset.tlWired !== "true") {
    editor.dataset.tlWired = "true";
    const hidden = document.getElementById("toolHttpHeaders");
    const current = (hidden && hidden.value.trim()) || "";
    if (current) {
      current.split("#").forEach((item) => { const p = splitHeaderItem(item); toolHttpAddHeaderRow(editor, p.key, p.value); });
    } else {
      TOOL_HTTP_DEFAULT_HEADERS.forEach((k) => toolHttpAddHeaderRow(editor, k, ""));
      toolHttpHeaderSync(editor);
    }
    editor.querySelector(".headers-add").addEventListener("click", () => toolHttpAddHeaderRow(editor, "", ""));
  }
  const resultEl = document.getElementById("toolHttpResult");
  if (resultEl) {
    try {
      const saved = Store.get(toolStorageKey("toolHttpResult"));
      if (saved) resultEl.value = saved;
    } catch (e) {}
  }
}

function toolHttpHeaderLines() {
  const hidden = document.getElementById("toolHttpHeaders")?.value || "";
  return hidden.split("#").map((item) => {
    const p = splitHeaderItem(item);
    const k = p.key.trim(), v = p.value.trim();
    return k && v ? `${k}: ${v}` : "";
  }).filter(Boolean).join("\n");
}

function toolHttpFetch() {
  const url = (document.getElementById("toolHttpUrl")?.value || "").trim();
  const method = document.getElementById("toolHttpMethod")?.value || "GET";
  const headers = toolHttpHeaderLines();
  const data = document.getElementById("toolHttpBody")?.value || "";
  const resultEl = document.getElementById("toolHttpResult");
  if (!url) { toolSetStatus("toolHttpStatus", "Укажи URL", false); return; }
  if (resultEl) resultEl.value = "";
  toolSetStatus("toolHttpStatus", "Запрашиваю...", true);
  const body = new URLSearchParams();
  body.set("url", url);
  body.set("method", method);
  body.set("headers", headers);
  body.set("data", data);
  fetch("/cgi-bin/http-fetch", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString()
  }).then((r) => r.json()).then((json) => {
    const text = toolDecodeB64Loose(json.output_b64 || json.error_b64 || "");
    let out = text, note = "";
    try { out = JSON.stringify(JSON.parse(text), null, 2); note = ", JSON"; } catch (e) {}
    if (resultEl) resultEl.value = out;
    try { Store.set(toolStorageKey("toolHttpResult"), out); } catch (e) {}
    const okStatus = Number(json.status) >= 200 && Number(json.status) < 300;
    const st = Number(json.status) > 0 ? `HTTP ${json.status}` : (json.ok ? "ответ получен" : "ошибка запроса");
    toolSetStatus("toolHttpStatus", st + note, !!json.ok || okStatus);
  }).catch((e) => {
    if (resultEl) resultEl.value = e.message;
    toolSetStatus("toolHttpStatus", "Ошибка CGI/fetch: " + e.message, false);
  });
}

// ---- xray2mihomo builder tab ----
const TOOL_X2M_DEFAULT_HEADERS = [
  ["user-agent", "Happ/3.22.1/Android/17800511170441525643"],
  ["x-hwid", ""],
  ["x-device-model", ""],
  ["x-device-os", ""],
  ["x-ver-os", ""]
];

function toolX2mHeaderSync(editor) {
  const hidden = document.getElementById("toolX2mHeaders");
  if (!hidden) return;
  const items = [];
  editor.querySelectorAll(".headers-row").forEach((row) => {
    const key = row.querySelector(".headers-key").value.trim();
    const value = row.querySelector(".headers-value").value.trim();
    if (key) items.push(key + "=" + value);
  });
  hidden.value = items.join("#");
  toolSaveInput(hidden);
  toolX2mBuild(true);
}

function toolX2mAddHeaderRow(editor, key, value) {
  const row = document.createElement("div");
  row.className = "headers-row";
  row.innerHTML = `<input class="headers-key" value="${escapeAttr(key)}" placeholder="Header"><input class="headers-value" value="${escapeAttr(value)}" placeholder="value"><button type="button">Удалить</button>`;
  editor.querySelector(".headers-rows").appendChild(row);
  row.querySelectorAll("input").forEach((input) => input.addEventListener("input", () => toolX2mHeaderSync(editor)));
  row.querySelector("button").addEventListener("click", () => { row.remove(); toolX2mHeaderSync(editor); });
}

function toolX2mInit() {
  const editor = document.querySelector("[data-x2m-headers]");
  if (editor && editor.dataset.tlWired !== "true") {
    editor.dataset.tlWired = "true";
    const hidden = document.getElementById("toolX2mHeaders");
    const current = (hidden && hidden.value.trim()) || "";
    if (current) {
      current.split("#").forEach((item) => { const p = splitHeaderItem(item); toolX2mAddHeaderRow(editor, p.key, p.value); });
    } else {
      TOOL_X2M_DEFAULT_HEADERS.forEach(([k, v]) => toolX2mAddHeaderRow(editor, k, v));
      toolX2mHeaderSync(editor);
    }
    editor.querySelector(".headers-add").addEventListener("click", () => toolX2mAddHeaderRow(editor, "", ""));
  }
  const resultEl = document.getElementById("toolX2mResult");
  if (resultEl) {
    try { const saved = Store.get(toolStorageKey("toolX2mResult")); if (saved) resultEl.value = saved; } catch (e) {}
  }
  toolX2mBuild(true);
}

function toolX2mBuild(quiet) {
  const sub = (document.getElementById("toolX2mSub")?.value || "").trim();
  const linkEl = document.getElementById("toolX2mLink");
  if (!sub) {
    if (linkEl) linkEl.value = "";
    if (!quiet) toolSetStatus("toolX2mStatus", "Укажи URL подписки", false);
    return "";
  }
  let out;
  try {
    let base = (document.getElementById("toolX2mEndpoint")?.value || "http://127.0.0.1:81/cgi-bin/xray2mihomo-sub").trim();
    if (!/^https?:\/\//i.test(base)) base = "http://" + base;
    out = new URL(base);
    out.searchParams.set("sub", sub);
    out.searchParams.set("format", document.getElementById("toolX2mFormat")?.value || "uri");
    const resolve = document.getElementById("toolX2mResolve")?.value || "openssl";
    if (resolve === "openssl") out.searchParams.set("resolve", "openssl");
    const hidden = document.getElementById("toolX2mHeaders")?.value || "";
    hidden.split("#").forEach((item) => {
      const p = splitHeaderItem(item);
      const key = (p.key || "").trim();
      const value = (p.value || "").trim();
      if (key && value) out.searchParams.set(key, value);
    });
  } catch (e) {
    if (linkEl) linkEl.value = "";
    if (!quiet) toolSetStatus("toolX2mStatus", "Ошибка endpoint: " + e.message, false);
    return "";
  }
  const link = out.toString();
  if (linkEl) {
    linkEl.value = link;
    try { Store.set(toolStorageKey("toolX2mLink"), link); } catch (e) {}
  }
  if (!quiet) toolSetStatus("toolX2mStatus", "Ссылка собрана", true);
  return link;
}

// Предпросмотр локального endpoint'а. В SUB_LINK ссылка ведёт на служебный
// loopback-порт 81 (его качает сам mihomo изнутри контейнера), но браузеру
// этот адрес недоступен — 127.0.0.1 для него означает машину пользователя.
// Поэтому для предпросмотра берём только path+query и дёргаем тот же CGI
// через панель на порту 80: браузер приложит basic-auth креды сам.
// Внешние endpoint'ы (worker) по-прежнему идут через http-fetch — их режет CORS.
function toolX2mLocalPath(link) {
  try {
    const u = new URL(link);
    const local = u.hostname === "127.0.0.1" || u.hostname === "localhost" || u.host === location.host;
    return local ? u.pathname + u.search : "";
  } catch (e) { return ""; }
}

function toolX2mFetch() {
  const link = toolX2mBuild(false);
  const resultEl = document.getElementById("toolX2mResult");
  if (!link) return;
  if (resultEl) resultEl.value = "";
  toolSetStatus("toolX2mStatus", "Запрашиваю...", true);
  const localPath = toolX2mLocalPath(link);
  if (localPath) {
    fetch(localPath)
      .then((r) => r.text().then((text) => ({ text, status: r.status, ok: r.ok })))
      .then((res) => {
        if (resultEl) resultEl.value = res.text;
        try { Store.set(toolStorageKey("toolX2mResult"), res.text); } catch (e) {}
        toolSetStatus("toolX2mStatus", "HTTP " + res.status, res.ok);
      })
      .catch((e) => {
        if (resultEl) resultEl.value = e.message;
        toolSetStatus("toolX2mStatus", "Ошибка запроса: " + e.message, false);
      });
    return;
  }
  const body = new URLSearchParams();
  body.set("url", link);
  body.set("method", "GET");
  body.set("headers", "");
  body.set("data", "");
  fetch("/cgi-bin/http-fetch", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: body.toString()
  }).then((r) => r.json()).then((json) => {
    const text = toolDecodeB64Loose(json.output_b64 || json.error_b64 || "");
    if (resultEl) resultEl.value = text;
    try { Store.set(toolStorageKey("toolX2mResult"), text); } catch (e) {}
    const okStatus = Number(json.status) >= 200 && Number(json.status) < 300;
    const st = Number(json.status) > 0 ? `HTTP ${json.status}` : (json.ok ? "ответ получен" : "ошибка запроса");
    toolSetStatus("toolX2mStatus", st, !!json.ok || okStatus);
  }).catch((e) => {
    if (resultEl) resultEl.value = e.message;
    toolSetStatus("toolX2mStatus", "Ошибка CGI/fetch: " + e.message, false);
  });
}
