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
    try { sessionStorage.setItem("uragiri", JSON.stringify(session)); } catch {}
    poll();
  } catch (e) { showError(e.message); }
}
function leave() {
  session = null; clearTimeout(timer);
  try { sessionStorage.removeItem("uragiri"); } catch {}
  $("home").hidden = false; $("game").hidden = true;
}

async function refresh() {
  const current = session;
  const state = await rpc("get_state", auth());
  if (session === current) render(state);
}
async function poll() {
  clearTimeout(timer);
  if (!session) return;
  try { await refresh(); showErrorIfNetwork(false); }
  catch (e) {
    if (e.message.startsWith("部屋が見つからない")) { leave(); showError(e.message); return; }
    showErrorIfNetwork(true, e.message);
  }
  clearTimeout(timer);
  if (session) timer = setTimeout(poll, 1500);
}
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

function render(s) {
  lastState = s;
  $("home").hidden = true; $("game").hidden = false;
  $("roomCode").textContent = session.code;
  const sec = Math.ceil(s.seconds_left || 0);
  $("status").textContent = {
    lobby: `参加者 ${s.players.length}/20`,
    talk: `第${s.round}/10R 相談 ${sec}秒`,
    vote: `第${s.round}/10R 秘密投票 ${sec}秒`,
    result: `第${s.round}/10R 結果 ${sec}秒`,
    finished: "最終結果",
  }[s.phase];
  $("lobby").hidden = s.phase !== "lobby";
  $("start").hidden = !s.me.is_host;
  $("start").disabled = s.players.length < 2;
  $("choice").hidden = !["talk", "vote"].includes(s.phase);
  $("skip").hidden = !(s.phase === "talk" && s.me.is_host);
  const picked = s.phase === "talk" ? s.me.declared : s.me.vote;
  $("choiceLabel").textContent = s.phase === "talk"
    ? "どちらに入れるか宣言しよう（ウソでもOK）"
    : `本当の票を入れよう（あなたの宣言：${LABEL[s.me.declared] || "なし"}）`;
  for (const [id, v] of [["a", "A"], ["b", "B"]]) $(id).classList.toggle("on", picked === v);
  $("again").hidden = !(s.phase === "finished" && s.me.is_host);

  $("result").replaceChildren();
  if (s.result) {
    const r = s.result;
    const win = r.a + r.b === 0 ? "投票なし"
      : r.b === 0 ? "全員協力！"
      : r.b <= r.a ? "裏切り成功！"
      : "裏切りすぎ！全員損";
    $("result").append(el("h2", win), el("p", `協力 ${r.a}票 ／ 裏切り ${r.b}票 ／ 寝返り ${r.betrayers}人`));
    const ul = el("ul", "");
    for (const row of r.rows) {
      const betray = row.vote && row.declared && row.vote !== row.declared;
      ul.append(el("li", `${row.name}：宣言 ${LABEL[row.declared] || "−"} → 投票 ${LABEL[row.vote] || "−"}${betray ? " 🗡寝返り" : ""}　${row.delta > 0 ? "+" : ""}${row.delta}`, betray ? "betray" : ""));
    }
    $("result").append(ul);
  }

  const count = (v) => s.players.filter((p) => p.declared === v).length;
  $("rankLabel").textContent = `順位表（${s.players.length}人）`
    + (s.phase === "talk" ? `　宣言 協力${count("A")}・裏切り${count("B")}` : "");
  if (s.phase === "finished" && lastPhase !== "finished") $("rank").open = true;
  lastPhase = s.phase;

  // 最終結果は常に順位順（サーバーの並び）
  $("sort").hidden = s.phase === "finished";
  $("sort").textContent = byCoins ? "並び：コインの多い順（押すと参加順）" : "並び：参加順（押すとコインの多い順）";
  const list = byCoins && s.phase !== "finished" ? [...s.players].sort((x, y) => y.coins - x.coins) : s.players;
  $("players").replaceChildren(...list.map((p) => {
    const li = el("li", "", p.online ? "" : "off");
    let tag = "";
    if (s.phase === "talk") tag = p.declared ? `宣言 ${LABEL[p.declared]}` : "考え中";
    if (s.phase === "vote") tag = p.voted ? "投票済" : "投票中";
    const mark = `${p.is_host ? "👑" : ""}${p.name === s.me.name ? "（あなた）" : ""}`;
    const coins = s.phase === "finished"
      ? `${p.rank}位 ${p.final}コイン（ボーナス+${p.bonus}）` : `${p.coins}コイン`;
    li.append(el("span", `${p.name}${mark}`), el("span", tag, "tag"), el("b", coins));
    return li;
  }));

  $("msg").disabled = s.phase === "vote";
  $("msg").placeholder = s.phase === "vote" ? "投票中は発言できません" : "相談する";
  const log = JSON.stringify(s.messages);
  if (log !== lastLog) {
    lastLog = log;
    $("log").replaceChildren(...s.messages.map((m) => el("li", `${m.name}：${m.body}`)));
    $("log").scrollTop = $("log").scrollHeight;
  }
}

$("sort").onclick = () => { byCoins = !byCoins; render(lastState); };
$("create").onclick = () => enter("create_room", { p_name: $("name").value });
$("join").onclick = () => enter("join_room", { p_code: $("code").value, p_name: $("name").value });
$("start").onclick = () => act("start_game");
$("skip").onclick = () => act("skip_talk");
$("again").onclick = () => act("play_again");
$("a").onclick = () => act("choose", { p_choice: "A" });
$("b").onclick = () => act("choose", { p_choice: "B" });
$("leave").onclick = async () => {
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
