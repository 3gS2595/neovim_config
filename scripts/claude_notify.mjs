// Claude Code hook: tell the nvim hosting this Claude session that Claude has
// finished its turn or is waiting on you. nvim (lua/baseline/claudenotify.lua)
// decides whether you're looking at that session and, if not, shows a Windows
// toast.
//
// Wired up in ~/.claude/settings.json on three events:
//   Stop                                   -> Claude finished responding
//   PreToolUse  AskUserQuestion|ExitPlanMode -> a question / plan approval opened
//   Notification permission_prompt|elicitation_dialog|elicitation_url_dialog
//
// $NVIM is set for every :terminal job, so it's only present when Claude runs
// inside nvim; anywhere else this exits without doing anything. The hook prints
// nothing, so Claude never reads its output as a hook decision.

import net from 'node:net';
import path from 'node:path';

// Hard cap: never hold Claude up for more than this, whatever happens.
setTimeout(() => process.exit(0), 3000).unref();

const addr = process.env.NVIM;
if (!addr) process.exit(0);

let raw = '';
process.stdin.setEncoding('utf8');
for await (const chunk of process.stdin) raw += chunk;

let input;
try {
  input = JSON.parse(raw);
} catch {
  process.exit(0);
}

// Markdown -> one line of plain text for the toast body.
function plain(s, max = 200) {
  const text = String(s || '')
    .replace(/```[\s\S]*?```/g, ' ')
    .replace(/`([^`]*)`/g, '$1')
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/^\s{0,3}(#+|[-*+]|\d+\.|>)\s+/gm, '')
    // ** * ~~ only: _ emphasis would eat the underscores in snake_case names.
    .replace(/(\*\*|\*|~~)(\S[^]*?\S|\S)\1/g, '$2')
    .replace(/\s+/g, ' ')
    .trim();
  return text.length > max ? text.slice(0, max - 1).trimEnd() + '…' : text;
}

function describe(ev) {
  const name = ev.hook_event_name;
  if (name === 'Stop') {
    return {
      kind: 'done',
      title: 'Claude finished',
      body: plain(ev.last_assistant_message) || 'Ready for your next message',
    };
  }
  if (name === 'PreToolUse' && ev.tool_name === 'AskUserQuestion') {
    const qs = (ev.tool_input && ev.tool_input.questions) || [];
    const more = qs.length > 1 ? ` (+${qs.length - 1} more)` : '';
    return {
      kind: 'question',
      title: 'Claude has a question',
      body: plain(qs[0] && qs[0].question, 200 - more.length) + more,
    };
  }
  if (name === 'PreToolUse' && ev.tool_name === 'ExitPlanMode') {
    return { kind: 'question', title: 'Claude has a plan ready', body: 'Waiting for you to approve it' };
  }
  if (name === 'Notification') {
    return { kind: 'attention', title: 'Claude needs you', body: plain(ev.message) };
  }
  return null;
}

const what = describe(input);
if (!what) process.exit(0);

const event = {
  ...what,
  // nvim walks up from this pid to the :terminal job it belongs to, so this
  // process must still be alive when nvim handles the request (we wait for the
  // reply below).
  pid: process.pid,
  session: String(input.session_id || ''),
  project: input.cwd ? path.basename(input.cwd) : '',
};

// --- minimal msgpack encoder (strings, non-negative ints, arrays, maps) ----

function encode(v, out) {
  if (v === null || v === undefined) {
    out.push(Buffer.from([0xc0]));
  } else if (typeof v === 'boolean') {
    out.push(Buffer.from([v ? 0xc3 : 0xc2]));
  } else if (typeof v === 'number') {
    const n = Math.max(0, Math.floor(v));
    if (n < 0x80) out.push(Buffer.from([n]));
    else if (n < 0x10000) out.push(Buffer.from([0xcd, n >> 8, n & 0xff]));
    else {
      const b = Buffer.alloc(5);
      b[0] = 0xce;
      b.writeUInt32BE(n >>> 0, 1);
      out.push(b);
    }
  } else if (typeof v === 'string') {
    const s = Buffer.from(v, 'utf8');
    const len = s.length;
    if (len < 32) out.push(Buffer.from([0xa0 | len]));
    else if (len < 0x100) out.push(Buffer.from([0xd9, len]));
    else if (len < 0x10000) out.push(Buffer.from([0xda, len >> 8, len & 0xff]));
    else {
      const b = Buffer.alloc(5);
      b[0] = 0xdb;
      b.writeUInt32BE(len, 1);
      out.push(b);
    }
    out.push(s);
  } else if (Array.isArray(v)) {
    if (v.length < 16) out.push(Buffer.from([0x90 | v.length]));
    else out.push(Buffer.from([0xdc, v.length >> 8, v.length & 0xff]));
    for (const x of v) encode(x, out);
  } else {
    const entries = Object.entries(v);
    if (entries.length < 16) out.push(Buffer.from([0x80 | entries.length]));
    else out.push(Buffer.from([0xde, entries.length >> 8, entries.length & 0xff]));
    for (const [k, x] of entries) {
      encode(k, out);
      encode(x, out);
    }
  }
  return out;
}

// Request (not notification) so we stay alive until nvim has resolved our
// pid; the reply's content doesn't matter.
const lua = "return require('baseline.claudenotify').on_hook(...)";
const msg = Buffer.concat(encode([0, 1, 'nvim_exec_lua', [lua, [event]]], []));

const sock = net.connect(addr);
sock.on('connect', () => sock.write(msg));
sock.on('data', () => process.exit(0));
sock.on('error', () => process.exit(0));
sock.on('close', () => process.exit(0));
