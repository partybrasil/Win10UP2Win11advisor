// Pruebas de integración del informe en Edge/Chrome mediante DevTools.
const { spawn } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const assert = require('node:assert/strict');

async function main() {
  const [report, browser] = process.argv.slice(2);
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'reporte-browser-'));
  const child = spawn(browser, ['--headless=new', '--disable-gpu', '--no-first-run',
    '--no-default-browser-check', '--remote-debugging-port=0', `--user-data-dir=${profile}`, 'about:blank'],
    { stdio: 'ignore' });
  let socket;
  try {
    const portFile = path.join(profile, 'DevToolsActivePort');
    for (let i = 0; i < 200 && !fs.existsSync(portFile); i++) {
      if (child.exitCode !== null) throw new Error('El navegador terminó antes de iniciar DevTools');
      await new Promise(resolve => setTimeout(resolve, 100));
    }
    const port = fs.readFileSync(portFile, 'utf8').split('\n')[0];
    const target = await (await fetch(`http://127.0.0.1:${port}/json/new?${encodeURIComponent(pathToFileURL(report).href)}`, { method: 'PUT' })).json();
    socket = new WebSocket(target.webSocketDebuggerUrl);
    await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });
    let id = 0;
    const pending = new Map();
    socket.onmessage = ({ data }) => {
      const msg = JSON.parse(data);
      if (!msg.id || !pending.has(msg.id)) return;
      const { resolve, reject } = pending.get(msg.id);
      pending.delete(msg.id);
      if (msg.error) reject(new Error(msg.error.message)); else resolve(msg.result);
    };
    const send = (method, params = {}) => new Promise((resolve, reject) => {
      const requestId = ++id;
      pending.set(requestId, { resolve, reject });
      socket.send(JSON.stringify({ id: requestId, method, params }));
    });
    const evaluate = async expression => {
      const result = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
      if (result.exceptionDetails) throw new Error(result.exceptionDetails.text);
      return result.result.value;
    };
    for (let i = 0; i < 100; i++) {
      if (await evaluate("document.readyState === 'complete' && document.querySelectorAll('#evb tr').length === 300")) break;
      await new Promise(resolve => setTimeout(resolve, 100));
    }
    assert.equal(await evaluate("document.querySelectorAll('#evb tr').length"), 300);
    assert.equal(await evaluate("[...document.querySelectorAll('.kpi')].find(x => x.querySelector('.t').textContent === 'Códigos distintos').querySelector('.v').textContent"), '3');
    assert.equal(await evaluate("document.querySelectorAll('#cb tr').length - JSON.parse(document.querySelector('#datos').textContent).codigos.length"), 0);
    assert.equal(await evaluate("document.querySelector('#hallazgo-1 a').hash"), '#hallazgo-1');
    assert.equal(await evaluate("document.querySelector('.evidencia').textContent.includes('0xC1900204')"), true);
    if (process.env.ADVISOR_CAPTURA) {
      await send('Emulation.setDeviceMetricsOverride', { width: 1200, height: 800, deviceScaleFactor: 1, mobile: false });
      await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: 'light' }] });
      const { data } = await send('Page.captureScreenshot', { format: 'png' });
      fs.writeFileSync(process.env.ADVISOR_CAPTURA, Buffer.from(data, 'base64'));
      await send('Emulation.clearDeviceMetricsOverride');
    }
    await send('Page.bringToFront');
    await evaluate("document.querySelector('[data-t=eventos]').click()");
    const focus = "document.querySelector('#evb .msg-toggle')";
    async function key(key, code, virtualKeyCode) {
      await send('Input.dispatchKeyEvent', { type: 'keyDown', key, code, windowsVirtualKeyCode: virtualKeyCode, text: key === 'Enter' ? '\r' : key });
      await send('Input.dispatchKeyEvent', { type: 'keyUp', key, code, windowsVirtualKeyCode: virtualKeyCode });
    }
    await evaluate("document.querySelector('#evb .chip').focus()");
    await key('Tab', 'Tab', 9);
    assert.equal(await evaluate(`document.activeElement === ${focus} && ${focus}.getAttribute('aria-expanded') === 'false'`), true);
    await key('Enter', 'Enter', 13);
    assert.equal(await evaluate(`${focus}.getAttribute('aria-expanded')`), 'true');
    assert.equal(await evaluate(`${focus}.classList.contains('open') && ${focus}.textContent.endsWith('EVENTO_FINAL </script>')`), true);
    await key(' ', 'Space', 32);
    assert.equal(await evaluate(`${focus}.getAttribute('aria-expanded')`), 'false');
    await evaluate("document.querySelector('#evq').value='EVENTO_FINAL';document.querySelector('#evq').dispatchEvent(new Event('input'))");
    assert.equal(await evaluate("document.querySelectorAll('#evb tr').length"), 1);
    await evaluate("document.querySelector('#lq').value='LOG_FINAL';document.querySelector('#lq').dispatchEvent(new Event('input'))");
    assert.equal(await evaluate("document.querySelectorAll('#lb tr').length"), 1);
    await evaluate("window.exportados=[];URL.createObjectURL=b=>{exportados.push(b);return '#';};HTMLAnchorElement.prototype.click=function(){};document.querySelector('#evcsv').click();document.querySelector('#lcsv').click()");
    assert.equal(await evaluate(`(async()=>{
      const datos=JSON.parse(document.getElementById('datos').textContent);
      const campo=v=>'"'+v.replace(/"/g,'""')+'"';
      return (await exportados[0].text()).includes(campo(datos.eventos[0][5])) &&
        (await exportados[1].text()).includes(campo(datos.logs[0][4]));
    })()`), true);
    await evaluate("['evq','lq'].forEach(id=>{let e=document.getElementById(id);e.value='coincide';e.dispatchEvent(new Event('input'));})");
    for (const scheme of ['light', 'dark']) {
      await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: scheme }] });
      assert.deepEqual(await evaluate("[...document.querySelectorAll('#evb .badge')].slice(0,5).map(e=>e.textContent)"), ['Crítico', 'Error', 'Advertencia', 'Información', 'Detallado']);
      const colors = await evaluate("[...document.querySelectorAll('#evb .badge')].slice(0,5).map(e=>[getComputedStyle(e).color,getComputedStyle(e).backgroundColor])");
      for (const pair of colors) {
        const luminance = color => {
          const channels = color.match(/\d+/g).slice(0, 3).map(Number).map(v => {
            v /= 255;
            return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4;
          });
          return channels[0] * 0.2126 + channels[1] * 0.7152 + channels[2] * 0.0722;
        };
        const [a, b] = pair.map(luminance).sort((x, y) => y - x);
        assert.ok((a + 0.05) / (b + 0.05) >= 4.5, `${scheme}: contraste insuficiente ${pair}`);
      }
    }
    await send('Emulation.setEmulatedMedia', { media: 'print' });
    assert.equal(await evaluate("getComputedStyle(document.querySelector('#evmas').parentNode).display"), 'none');
    await send('Emulation.setEmulatedMedia', { media: '' });
    await evaluate("window.impresion=null;window.addEventListener('beforeprint',()=>{impresion={ev:document.querySelectorAll('#evb tr').length,lg:document.querySelectorAll('#lb tr').length,evq:document.querySelector('#evq').value,lq:document.querySelector('#lq').value};})");
    await send('Page.printToPDF', { printBackground: true });
    assert.deepEqual(await evaluate('impresion'), { ev: 320, lg: 320, evq: 'coincide', lq: 'coincide' });
    assert.deepEqual(await evaluate("[document.querySelectorAll('#evb tr').length,document.querySelectorAll('#lb tr').length]"), [300, 300]);
    console.log('OK   navegador: búsqueda, CSV, teclado, contraste e impresión filtrada');
  } finally {
    if (socket) socket.close();
    if (child.exitCode === null) {
      child.kill();
      await new Promise(resolve => child.once('exit', resolve));
    }
    fs.rmSync(profile, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 });
  }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
