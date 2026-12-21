#!/usr/bin/env node
/**
 * dsh-login-link-push.mjs —— DSH 重启后自动获取新的手机登录链接并推送。
 *
 * 逻辑：
 *   1. 用 E:\dsh\.dsh\.credentials.yaml 里 client-connection/browser-session 的
 *      secret 自签 owner cookie（v1 浏览器型，两个 authority 都带）。
 *   2. POST https://web.quxj.net/api/remoteConnection/loginUrl 拿长期链接
 *      （Host 重启前有效，重启后换新）。
 *   3. 与上次推送的 token 指纹比较：没变就不推（避免刷屏）；变了才推。
 *   4. 推送三通道：微信（wx_send_v2.mjs）→ QQ（qq_direct_send.mjs）→ 邮箱（sendmail.py），任一成功即可。
 *
 * 只读取凭据、不打印 secret、不改 DSH 配置。
 * 用法：node dsh-login-link-push.mjs [--force] [--dry-run]
 */
import { createHash, createHmac, randomBytes } from 'node:crypto'
import { readFileSync, writeFileSync, existsSync, mkdirSync, unlinkSync } from 'node:fs'
import { spawnSync } from 'node:child_process'

const BASE = 'https://web.quxj.net'
const CRED = 'E:/dsh/.dsh/.credentials.yaml'
const STATE = 'E:/dsh/.dsh/dsh-login-link-state.json'
const NODE = 'D:/DeepSeek Harness/resources/runtime/primary-runtime/dependencies/node/bin/node.exe'
const WX = 'E:/dsh/tools/wx_send_v2.mjs'
const MAIL = 'E:/dsh/tools/mail/sendmail.py'
const PY = 'D:/DeepSeek Harness/resources/runtime/primary-runtime/dependencies/python/python.exe'
const QQ = 'E:/dsh/tools/qq_direct_send.mjs'

const force = process.argv.includes('--force')
const dryRun = process.argv.includes('--dry-run')
const b64u = (buf) => Buffer.from(buf).toString('base64url')

function log(msg) { console.log('[login-push] ' + msg) }

function ownerCookies() {
  const yaml = readFileSync(CRED, 'utf8')
  const m = yaml.match(/client-connection\/browser-session:[\s\S]*?secret:\s*([A-Za-z0-9_-]+)/)
  if (!m) throw new Error('凭据里找不到 client-connection/browser-session secret')
  const secret = Buffer.from(m[1], 'base64url')
  return ['https://web.quxj.net', 'web.quxj.net'].map((authority) => {
    const now = Date.now()
    const body = b64u(Buffer.from(JSON.stringify({
      version: 1,
      deviceKind: 'browser',
      nonce: b64u(randomBytes(16)),
      authority,
      issuedAt: now,
      expiresAt: now + 30 * 24 * 3600 * 1000,
    }), 'utf8'))
    const sig = b64u(createHmac('sha256', secret).update(body).digest())
    const name = 'dsh-auth-' + b64u(createHash('sha256').update(authority).digest())
    return `${name}=v1.${body}.${sig}`
  }).join('; ')
}

async function fetchLoginUrl() {
  const res = await fetch(BASE + '/api/remoteConnection/loginUrl', {
    method: 'POST',
    headers: { 'content-type': 'application/json', cookie: ownerCookies() },
    body: JSON.stringify({
      type: 'client-request',
      rpcId: 'lp' + Date.now(),
      method: 'remoteConnection/loginUrl',
      payload: { args: {} },
    }),
    redirect: 'manual',
    signal: AbortSignal.timeout(15000),
  })
  if (res.status !== 200) throw new Error('API status ' + res.status)
  const json = JSON.parse(await res.text())
  if (!json.result?.ok) throw new Error('API error ' + JSON.stringify(json.result?.error))
  return json.result.value
}

function readState() {
  try { return JSON.parse(readFileSync(STATE, 'utf8')) } catch { return {} }
}
function saveState(s) {
  const dir = STATE.substring(0, STATE.lastIndexOf('/'))
  if (!existsSync(dir)) mkdirSync(dir, { recursive: true })
  writeFileSync(STATE, JSON.stringify(s, null, 2), 'utf8')
}

function sendWx(text) {
  const r = spawnSync(NODE, [WX, '--text', text], { encoding: 'utf8', timeout: 60000 })
  const ok = r.status === 0 && /\[wx\] 文字已发送/.test(r.stdout || '')
  log('微信推送 ' + (ok ? '成功' : '失败: ' + String(r.stderr || r.stdout || '').slice(-300)))
  return ok
}
function sendQQ(text) {
  const tmp = 'E:/dsh/tmp/dsh-login-link-qq.txt'
  try {
    writeFileSync(tmp, text, 'utf8')
    const r = spawnSync(NODE, [QQ, tmp], { encoding: 'utf8', timeout: 60000 })
    const ok = r.status === 0 && /"ok":\s*true/.test(r.stdout || '')
    log('QQ 推送 ' + (ok ? '成功' : '失败: ' + String(r.stderr || r.stdout || '').slice(-300)))
    return ok
  } catch (e) {
    log('QQ 推送 失败: ' + String(e?.message || e))
    return false
  } finally {
    try { unlinkSync(tmp) } catch {}
  }
}function sendMail(subject, text) {
  const r = spawnSync(PY, ['-X', 'utf8', MAIL, '--to', 'qunewhero@qq.com', '--subject', subject, '--body', text], { encoding: 'utf8', timeout: 60000 })
  const ok = r.status === 0
  log('邮箱推送 ' + (ok ? '成功' : '失败: ' + String(r.stderr || r.stdout || '').slice(-300)))
  return ok
}

async function main() {
  const url = await fetchLoginUrl()
  const token = new URL(url).searchParams.get('token') || ''
  const fp = createHash('sha256').update(token).digest('hex').slice(0, 16)
  const prev = readState()
  log('拿到登录链接，指纹=' + fp + (prev.fp === fp ? '（与上次相同）' : '（新链接）'))

  if (!force && prev.fp === fp) {
    log('链接未变化，跳过推送')
    return
  }

  const text = '【DSH 手机远程登录链接】\n' + url + '\n\nDSH 刚重启或有新链接，点开即可登录（Host 重启前有效，勿转发）。'
  if (dryRun) {
    log('DRY-RUN，不实际推送。内容：\n' + text)
    return
  }

  const wxOk = sendWx(text)
  const qqOk = wxOk ? false : sendQQ(text)   // 微信失败才走 QQ，避免重复刷屏
  const mailOk = sendMail('DSH 手机远程登录链接', text)
  if (wxOk || qqOk || mailOk) {
    saveState({ fp, url, pushedAt: new Date().toISOString(), wxOk, qqOk, mailOk })
    log('已记录状态')
  } else {
    log('三个通道都失败，未记录状态，下次重试')
    process.exitCode = 1
  }
}

main().catch((e) => { log('ERROR ' + String(e?.message || e)); process.exitCode = 1 })
