let token = null; // in memory only: never localStorage
const $ = (id) => document.getElementById(id);
const say = (t) => { $('msg').textContent = t; };
const rupees = (p) => (p / 100).toFixed(2);

async function api(path, opts = {}) {
  const headers = { 'Content-Type': 'application/json' };
  if (token) headers.Authorization = `Bearer ${token}`;
  const res = await fetch(`/api${path}`, { ...opts, headers });
  if (res.status === 401 && token) { token = null; $('app').hidden = true; $('auth').hidden = false; }
  const body = res.status === 204 ? null : await res.json().catch(() => null);
  if (!res.ok) throw new Error(body?.error || `HTTP ${res.status}`);
  return body;
}

const creds = () => JSON.stringify({ email: $('email').value, password: $('password').value });

$('register').onclick = async () => {
  try { await api('/register', { method: 'POST', body: creds() }); say('Registered. Now log in.'); }
  catch (e) { say(e.message); }
};

$('login').onclick = async () => {
  try {
    token = (await api('/login', { method: 'POST', body: creds() })).token;
    $('password').value = '';
    $('auth').hidden = true; $('app').hidden = false; say('');
    await refresh();
  } catch (e) { say(e.message); }
};

async function refresh() {
  const s = await api('/summary');
  $('summary').textContent =
    `Income ₹${rupees(s.income_paise)} · Expenses ₹${rupees(s.expense_paise)} · Balance ₹${rupees(s.balance_paise)}`;
  const list = $('list');
  list.replaceChildren();
  for (const t of await api('/transactions')) {
    const li = document.createElement('li');
    li.textContent = `${t.occurred_on}  ${t.category}  ₹${rupees(t.amount_paise)}  ${t.note}`;
    const del = document.createElement('button');
    del.textContent = 'Delete';
    del.onclick = async () => { await api(`/transactions/${t.id}`, { method: 'DELETE' }); refresh(); };
    li.append(' ', del);
    list.append(li);
  }
}

$('add').onsubmit = async (e) => {
  e.preventDefault();
  try {
    await api('/transactions', { method: 'POST', body: JSON.stringify({
      amount_paise: Math.round(parseFloat($('amount').value) * 100),
      category: $('category').value, note: $('note').value, occurred_on: $('date').value,
    }) });
    e.target.reset();
    await refresh();
  } catch (err) { say(err.message); }
};
