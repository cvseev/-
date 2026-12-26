"use strict";
// DBには A / B で保存し、画面ではこの名前で表示する
const LABEL = { A: "協力", B: "裏切り" };
const $ = (id) => document.getElementById(id);
let session = null, timer = null, lastLog = "", lastPhase = "", byCoins = false, lastState = null;
try { session = JSON.parse(sessionStorage.getItem("uragiri")); } catch {}

async function rpc(name, args) {
  const res = await fetch(`${CONFIG.url}/rest/v1/rpc/${name}`, {
    method: "POST",
    headers: { apikey: CONFIG.key, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  const text = await res.text();
  const data = text ? JSON.parse(text) : null;
  if (!res.ok) throw new Error(data?.code === "PGRST202"
    ? "データベースの準備がまだです（schema.sql を実行してください）" : data?.message || "通信エラー");
  return data;
}
const auth = () => ({ p_code: session.code, p_token: session.token });

function showError(message) {
  $("error").textContent = message || "";
  $("error").hidden = !message;
}
async function act(name, args = {}) {
  try { showError(); await rpc(name, { ...auth(), ...args }); await refresh(); return true; }
  catch (e) { showError(e.message); return false; }
}

async function enter(name, args) {
  try {
    showError();
    session = await rpc(name, args);
    try {
      sessionStorage.setItem("uragiri", JSON.stringify(session));
      localStorage.setItem("uragiri-last", JSON.stringify({ ...session, name: args.p_name.trim() }));
    } catch {}
    poll();
  } catch (e) { showError(e.message); }
}
// 閉じたタブから戻れるように、最後に入った部屋を端末に覚えておく
function saved() {
  try { return JSON.parse(localStorage.getItem("uragiri-last")); } catch { return null; }
}
function drawRejoin() {
  const last = saved();
  $("rejoin").hidden = !last;
  if (last) $("rejoin").textContent = `部屋 ${last.code} に「${last.name}」で戻る`;
}
function leave() {
  const token = session?.token;
  session = null; lastState = null; shownPhase = ""; clearTimeout(timer);
  try {
    // 別のタブで入った部屋の記録は消さない
    if (saved()?.token === token) localStorage.removeItem("uragiri-last");
    sessionStorage.removeItem("uragiri");
  } catch {}
  drawRejoin();
  $("home").hidden = false; $("game").hidden = true;
}

// 通信の往復の中間を基準に締切を端末の時計へ換算し、全員の残り秒数をそろえる
let sent = 0, applied = 0;
const TIMED = ["talk", "vote", "result"];
async function refresh() {
  const current = session, seq = ++sent, t0 = Date.now();
  const state = await rpc("get_state", auth());
  if (session !== current || seq < applied) return; // 追い越された古い応答は捨てる
  applied = seq;
  state.deadline = TIMED.includes(state.phase) ? (t0 + Date.now()) / 2 + state.seconds_left * 1000 : null;
  render(state);
}
async function poll() {
  clearTimeout(timer);
  if (!session) return;
  try { await refresh(); showErrorIfNetwork(false); }
  catch (e) {
    if (e.message.startsWith("部屋が見つからない")) { leave(); showError("部屋から退出しました（退出させられたか、部屋がなくなりました）"); return; }
    showErrorIfNetwork(true, e.message);
  }
  clearTimeout(timer);
  // 締切の直後に取りに行き、画面が切り替わるタイミングをそろえる
  const wait = lastState?.deadline ? Math.min(1000, Math.max(250, lastState.deadline - Date.now() + 100)) : 1000;
  if (session) timer = setTimeout(poll, wait);
}

const INTRO = 2; // フェーズ名を表示する秒数
let finishedAt = 0, shownPhase = "";
function drawClock() {
  const s = session && lastState;
  if (!s) { $("clock").hidden = $("banner").hidden = true; return; }
  if (s.phase !== shownPhase) {
    if (s.phase === "finished" && shownPhase) finishedAt = Date.now() + INTRO * 1000;
    shownPhase = s.phase;
  }
  const limit = { talk: 60, vote: 30, result: (s.result?.duration || 12) - INTRO }[s.phase];
  const left = s.deadline ? Math.max(0, (s.deadline - Date.now()) / 1000) : 0;
  const intro = (s.deadline && left > limit) || (s.phase === "finished" && Date.now() < finishedAt);
  $("banner").hidden = !intro;
  if (intro) {
    $("bannerSub").textContent = s.phase === "finished" ? "全ラウンド終了"
      : s.total > 1 && s.round === s.total ? "🔥 最終ラウンド（点数2倍）" : `第${s.round}ラウンド`;
    $("bannerTitle").textContent = { talk: "宣言フェーズ", vote: "選択フェーズ", result: "開票フェーズ", finished: "最終結果" }[s.phase];
  }
  $("clock").hidden = !s.deadline;
  if (!s.deadline) return;
  const shown = Math.min(limit, left);
  $("seconds").textContent = Math.ceil(shown);
  $("progress").style.width = `${(shown / limit) * 100}%`;
  $("clock").classList.toggle("urgent", s.phase !== "result" && shown <= 10);
}
setInterval(drawClock, 100);
let offline = false;
function showErrorIfNetwork(failed, message) {
  if (failed) showError(message); else if (offline) showError();
  offline = failed;
}

function el(tag, text, cls) {
  const node = document.createElement(tag);
  node.textContent = text;
  if (cls) node.className = cls;
  return node;
}

let playersKey = "";
function renderPlayers(s) {
  const count = (v) => s.players.filter((p) => p.declared === v).length;
  $("rankLabel").textContent = `順位表（${s.players.length}人）`
    + (s.phase === "talk" ? `　宣言 協力${count("A")}・裏切り${count("B")}` : "");
  if (s.phase === "finished" && lastPhase !== "finished") $("rank").open = true;
  lastPhase = s.phase;

  // 最終結果は常に順位順（サーバーの並び）
  $("sort").hidden = s.phase === "finished";
  $("sort").textContent = byCoins ? "並び：コインの多い順（押すと参加順）" : "並び：参加順（押すとコインの多い順）";
  // 開票が終わるまで、コインは増減前で表示する
  const hidden = s.phase === "result" && reveal && reveal.shown < reveal.rows.length ? reveal.rows : [];
  const before = new Map(hidden.map((x) => [x.name, x.before ?? undefined]));
  const players = s.players.map((p) => ({ ...p, coins: before.get(p.name) ?? p.coins }));
  const list = byCoins && s.phase !== "finished" ? players.sort((x, y) => y.coins - x.coins) : players;
  const key = JSON.stringify([list, s.phase, s.me.is_gm, session.code]);
  if (key === playersKey) return;
  playersKey = key;
  $("players").replaceChildren(...list.map((p) => {
    const li = el("li", "", p.online ? "" : "off");
    let tag = "";
    if (s.phase === "talk") tag = p.declared ? `宣言 ${LABEL[p.declared]}` : "考え中";
    if (s.phase === "vote") tag = p.voted ? "選択済" : "選択中";
    const mark = `${p.is_host ? "👑" : ""}${p.name === s.me.name ? "（あなた）" : ""}`;
    const coins = s.phase === "finished"
      ? `${p.rank}位 ${p.final}コイン（ボーナス+${p.bonus}）` : `${p.coins}コイン`;
    li.append(el("span", `${p.name}${mark}`), el("span", tag, "tag"), el("b", coins));
    if (s.me.is_gm) {
      const kick = el("button", "退出", "kick");
      kick.onclick = () => { if (confirm(`${p.name}さんを退出させますか？`)) act("kick_player", { p_name: p.name }); };
      li.append(kick);
    }
    return li;
  }));
}

let partnerKey = "";
function renderPromise(s) {
  const pr = s.promise;
  const talking = s.phase === "talk";
  $("incoming").replaceChildren(...(talking && pr && s.powers !== false ? pr.incoming : []).map((x) => {
    const box = el("div", "", "panel ask");
    const pair = el("div", "", "pair");
    for (const [label, ok] of [["約束する", true], ["断る", false]]) {
      const button = el("button", label, ok ? "" : "sub");
      button.onclick = () => act("answer_promise", { p_id: x.id, p_accept: ok });
      pair.append(button);
    }
    box.append(el("b", `🤝 ${x.from}さんから「2人で${LABEL[x.choice]}」の約束`), pair);
    return box;
  }));
  $("promise").hidden = !pr || s.powers === false || !["talk", "vote"].includes(s.phase) || (s.phase === "vote" && !pr.list.length);
  if (!pr) return;
  $("promises").replaceChildren(...pr.list.map((x) => el("li", `${x.from} 🤝 ${x.to}：2人で${LABEL[x.choice]}`)));
  $("promiseForm").hidden = !talking || pr.used || s.me.is_gm;
  $("promiseNote").textContent = !talking || s.me.is_gm ? "" : pr.used ? "あなたはもう約束を使いました"
    : pr.outgoing ? `${pr.outgoing.to}さんの返事待ち（2人で${LABEL[pr.outgoing.choice]}）` : "相手を選んで申し込もう";
  const names = s.players.map((p) => p.name).filter((n) => n !== s.me.name && !pr.taken.includes(n));
  const key = JSON.stringify(names);
  if (key !== partnerKey) { // 選んでいる最中に作り直さない
    partnerKey = key;
    const chosen = $("partner").value;
    $("partner").replaceChildren(...names.map((n) => new Option(n, n)));
    if (names.includes(chosen)) $("partner").value = chosen;
  }
}

const itemKeys = {};
function renderItems(s) {
  $("items").hidden = s.phase !== "vote" || !s.items || s.me.is_gm || s.powers === false;
  if ($("items").hidden) return;
  for (const [kind, label] of [["accuse", "告発する"], ["ride", "便乗する"]]) {
    const item = s.items[kind], select = $(`${kind}Target`), button = $(kind);
    // 1ラウンドに使える権利は1つ（約束が成立したラウンドも含む）
    const other = s.items[kind === "accuse" ? "ride" : "accuse"].target
      || s.promise.list.some((x) => x.from === s.me.name || x.to === s.me.name);
    const blocked = !item.used && !item.target && Boolean(other);
    const names = s.players.filter((p) => p.name !== s.me.name && (kind === "ride" || p.declared)).map((p) => p.name);
    const key = JSON.stringify(names);
    if (key !== itemKeys[kind]) { // 選んでいる最中に作り直さない
      itemKeys[kind] = key;
      const chosen = select.value;
      select.replaceChildren(...names.map((n) => new Option(n, n)));
      if (names.includes(chosen)) select.value = chosen;
    }
    if (item.target) select.value = item.target;
    select.disabled = item.used || blocked || Boolean(item.target);
    button.disabled = item.used || blocked || (!item.target && !names.length);
    button.textContent = item.used ? "使用済み" : item.target ? "取り消す" : blocked ? "次回以降" : label;
    button.classList.toggle("sub", Boolean(item.target));
    button.onclick = () => act("use_item", { p_kind: kind, p_to: item.target ? null : select.value });
  }
}

// 開票：1人ずつ公開する。サーバーの残り時間を基準にするので全員の画面がほぼ揃う
const FIRST = 1000, STEP = 2000;
let reveal = null;

function renderResult(s) {
  const r = s.result;
  if (!r) { clearInterval(reveal?.timer); reveal = null; $("result").replaceChildren(); return; }
  const key = `${session.code}:${s.round}`;
  if (reveal?.key === key) return;
  clearInterval(reveal?.timer);
  const duration = r.duration || 12;
  const elapsed = s.phase === "finished" ? Infinity : (duration - INTRO) * 1000 - (s.deadline - Date.now());
  reveal = { key, rows: r.rows, shown: 0, start: Date.now() - elapsed };
  const head = el("h2", ""), sub = el("p", ""), list = el("ul", "", "reveal");
  $("result").replaceChildren(head, sub, list);
  const tick = () => {
    const due = Math.max(0, Math.min(r.rows.length, Math.floor((Date.now() - reveal.start - FIRST) / STEP) + 1));
    const added = due > reveal.shown;
    while (reveal.shown < due) list.prepend(card(r.rows[reveal.shown++]));
    const open = r.rows.slice(0, reveal.shown);
    const done = reveal.shown === r.rows.length;
    const votes = (v) => open.filter((x) => x.vote === v).length;
    head.textContent = !done ? `開票中… ${reveal.shown}/${r.rows.length}`
      : r.a + r.b === 0 ? "投票なし"
      : r.b === 0 ? "全員協力！"
      : r.b <= r.a ? "裏切り成功！"
      : "裏切りすぎ！全員損";
    sub.textContent = `協力 ${votes("A")}票 ／ 裏切り ${votes("B")}票 ／ 寝返り ${open.filter(betrayed).length}人`;
    list.classList.toggle("done", done);
    if (done) clearInterval(reveal.timer);
    if (added && lastState) renderPlayers(lastState);
  };
  reveal.timer = setInterval(tick, 200);
  tick();
}

const betrayed = (row) => Boolean(row.vote && row.declared && row.vote !== row.declared);

function card(row) {
  const kind = !row.vote ? "未投票" : !row.declared ? "宣言なし" : betrayed(row) ? "🗡 寝返り！" : "宣言どおり";
  const li = el("li", "", betrayed(row) ? "betray" : "");
  const top = el("div", "", "who");
  top.append(el("b", row.name), el("span", kind), el("b", `${row.delta > 0 ? "+" : ""}${row.delta}`, "delta"));
  const flow = el("div", "", "flow");
  const chip = (title, v, cls) => {
    const box = el("div", "", `chip ${v || "none"} ${cls}`);
    box.append(el("small", title), el("b", LABEL[v] || "なし"));
    return box;
  };
  flow.append(chip("宣言", row.declared, ""), el("span", "➜", "arrow"), chip("投票", row.vote, "late"));
  li.append(top, flow);
  for (const x of row.items || []) {
    const text = x.type === "ride" ? `🚣 ${x.who}に便乗`
      : x.type === "accuse" ? `🔎 ${x.who}を告発 → ${x.hit ? "当たり！" : "外れ"}`
      : `🔎 ${x.who}に告発された → ${x.hit ? "見破られた！" : "潔白！"}`;
    const line = el("div", `${text} `, "pline");
    line.append(el("b", `${x.pts > 0 ? "+" : ""}${x.pts}`, "delta"));
    li.append(line);
  }
  if (row.promise) {
    const x = row.promise, line = el("div", `🤝 ${x.partner}と「2人で${LABEL[x.choice]}」→ ${x.kept ? "守った" : "破った！"} `, x.kept ? "pline" : "pline broke");
    line.append(el("b", `${x.pts > 0 ? "+" : ""}${x.pts}`, "delta"));
    li.append(line);
  }
  return li;
}

function render(s) {
  lastState = s;
  drawClock();
  $("home").hidden = true; $("game").hidden = false;
  $("roomCode").textContent = session.code;
  const roundName = s.total > 1 && s.round === s.total ? "🔥最終R（2倍）" : `第${s.round}/${s.total}R `;
  $("status").textContent = {
    lobby: `プレイヤー ${s.players.length}/20`,
    talk: `${roundName}宣言フェーズ`,
    vote: `${roundName}選択フェーズ`,
    result: `${roundName}開票フェーズ`,
    finished: "最終結果",
  }[s.phase];
  $("gmLine").textContent = s.gm ? `🎩 ゲームマスター：${s.gm}${s.me.is_gm ? "（あなた）" : ""}` : "";
  for (const node of [$("choiceLabel"), $("a").parentElement]) node.hidden = s.me.is_gm;
  $("lobby").hidden = s.phase !== "lobby";
  $("start").hidden = $("roundsLabel").hidden = $("powersLabel").hidden = !s.me.is_host;
  $("start").disabled = s.players.length < 2;
  $("choice").hidden = !["talk", "vote"].includes(s.phase);
  $("skip").hidden = !(s.phase === "talk" && s.me.is_host);
  const picked = s.phase === "talk" ? s.me.declared : s.me.vote;
  $("choiceLabel").textContent = s.phase === "talk"
    ? "どちらに入れるか宣言しよう（ウソでもOK）"
    : `本当の票を入れよう（あなたの宣言：${LABEL[s.me.declared] || "なし"}）`;
  for (const [id, v] of [["a", "A"], ["b", "B"]]) $(id).classList.toggle("on", picked === v);
  $("again").hidden = !(s.phase === "finished" && s.me.is_host);

  renderPromise(s);
  renderItems(s);
  renderResult(s);

  renderPlayers(s);

  $("msg").disabled = s.phase === "vote";
  $("msg").placeholder = s.phase === "vote" ? "選択中は発言できません" : "相談する";
  const log = JSON.stringify(s.messages);
  if (log !== lastLog) {
    lastLog = log;
    $("log").replaceChildren(...s.messages.map((m) => el("li", `${m.name}：${m.body}`)));
    $("log").scrollTop = $("log").scrollHeight;
  }
}

$("sort").onclick = () => { byCoins = !byCoins; render(lastState); };
for (const [id, v] of [["promiseA", "A"], ["promiseB", "B"]]) {
  $(id).onclick = () => act("propose_promise", { p_to: $("partner").value, p_choice: v });
}
$("rejoin").onclick = () => {
  const last = saved();
  if (!last) return drawRejoin();
  showError();
  session = { code: last.code, token: last.token };
  try { sessionStorage.setItem("uragiri", JSON.stringify(session)); } catch {}
  poll();
};
drawRejoin();
$("create").onclick = () => enter("create_room", { p_name: $("name").value });
$("join").onclick = () => enter("join_room", { p_code: $("code").value, p_name: $("name").value });
$("start").onclick = () => act("start_game", { p_rounds: Number($("rounds").value), p_powers: $("powers").checked });
$("skip").onclick = () => act("skip_talk");
$("again").onclick = () => act("play_again");
$("a").onclick = () => act("choose", { p_choice: "A" });
$("b").onclick = () => act("choose", { p_choice: "B" });
$("leave").onclick = async () => {
  if (lastState && !["lobby", "finished"].includes(lastState.phase)
      && !confirm("退出すると、このゲームには戻れません。退出しますか？")) return;
  try { await rpc("leave_room", auth()); } catch {}
  leave(); showError();
};
$("say").onsubmit = async (e) => {
  e.preventDefault();
  const body = $("msg").value.trim();
  if (body && await act("send_message", { p_body: body })) $("msg").value = "";
};
$("invite").onclick = async () => {
  const link = `${location.origin}${location.pathname}?room=${session.code}`;
  try { await navigator.clipboard.writeText(link); $("invite").textContent = "コピーしました"; }
  catch { prompt("このリンクを共有してください", link); }
};

$("code").value = new URLSearchParams(location.search).get("room") || "";
if (session && $("code").value && $("code").value.toUpperCase() !== session.code) session = null;
poll();

// ボタンの効果音（音声ファイルなしで、その場で作る）
let audio = null, muted = false;
try { muted = localStorage.getItem("uragiri-muted") === "1"; } catch {}
function beep(from, to, length = 0.09) {
  if (muted) return;
  try {
    audio ||= new (window.AudioContext || window.webkitAudioContext)();
    audio.resume(); // iPhoneではタップの中で再開する必要がある
    const t = audio.currentTime, osc = audio.createOscillator(), gain = audio.createGain();
    osc.type = "triangle";
    osc.frequency.setValueAtTime(from, t);
    osc.frequency.exponentialRampToValueAtTime(to, t + length);
    gain.gain.setValueAtTime(0.18, t);
    gain.gain.exponentialRampToValueAtTime(0.001, t + length);
    osc.connect(gain).connect(audio.destination);
    osc.start(t); osc.stop(t + length);
  } catch {} // 音が出せない環境ではそのまま遊べるようにする
}
// ノイズの高さを一気に上げて「シュッ」という音を作る
function swish(length = 0.22) {
  if (muted) return;
  try {
    audio ||= new (window.AudioContext || window.webkitAudioContext)();
    audio.resume();
    const t = audio.currentTime;
    const buffer = audio.createBuffer(1, Math.ceil(audio.sampleRate * length), audio.sampleRate);
    const data = buffer.getChannelData(0);
    for (let i = 0; i < data.length; i++) data[i] = Math.random() * 2 - 1;
    const noise = audio.createBufferSource(), filter = audio.createBiquadFilter(), gain = audio.createGain();
    noise.buffer = buffer;
    filter.type = "bandpass";
    filter.Q.value = 1.2;
    filter.frequency.setValueAtTime(600, t);
    filter.frequency.exponentialRampToValueAtTime(6000, t + length);
    gain.gain.setValueAtTime(0.001, t);
    gain.gain.exponentialRampToValueAtTime(0.5, t + length * 0.4);
    gain.gain.exponentialRampToValueAtTime(0.001, t + length);
    noise.connect(filter).connect(gain).connect(audio.destination);
    noise.start(t);
  } catch {}
}
const SOUNDS = { a: [520, 880, 0.14], b: [330, 150, 0.18], start: [440, 990, 0.25] };
function drawMute() { $("mute").textContent = muted ? "🔇 音：オフ" : "🔊 音：オン"; }
document.addEventListener("click", (e) => {
  const button = e.target.closest("button, summary");
  if (!button) return;
  if (button.id === "mute") {
    muted = !muted;
    try { localStorage.setItem("uragiri-muted", muted ? "1" : "0"); } catch {}
    drawMute();
  }
  // 順位表の開閉は「シュッ」
  if (button.id === "rankLabel") { swish(); return; }
  beep(...(SOUNDS[button.id] || [660, 720]));
}, true);
drawMute();
