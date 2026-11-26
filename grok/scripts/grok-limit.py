#!/usr/bin/env python3
"""Остаток недельного лимита Grok: невидимо открывает окно Grok, набирает /usage и читает экран.
Модель не вызывается. Печатает одну строку: used=<проценты> tier=<тариф> resets=<когда>, либо error=<причина>."""
import fcntl, os, pty, re, select, signal, struct, sys, termios, time

GROK = os.environ.get('GROK_BIN') or os.path.expanduser('~/.grok/bin/grok')
HOME_DIR = os.path.join(os.environ.get('GROK_TASKS') or os.path.expanduser('~/.cache/grok-tasks'), 'check')
R, C = 45, 140


def render(b):
    """Мини-терминал: раскладывает вывод окна по сетке R×C, чтобы прочитать экран как текст."""
    t = b.decode('utf-8', 'replace'); g = [[' '] * C for _ in range(R)]; r = c = i = 0
    while i < len(t):
        ch = t[i]
        if ch == '\x1b':
            m = re.match(r'\x1b\[([0-9;?<>=]*)([ -/]*)([@-~])', t[i:])
            if m:
                p, f = m.group(1), m.group(3)
                n = [int(x) if x.isdigit() else 0 for x in p.split(';')] if p and p[0] not in '?<>=' else []
                a = n[0] if n and n[0] else 1
                if f in 'Hf': r = a - 1; c = (n[1] if len(n) > 1 and n[1] else 1) - 1
                elif f == 'G': c = a - 1
                elif f == 'd': r = a - 1
                elif f == 'A': r -= a
                elif f == 'B': r += a
                elif f == 'C': c += a
                elif f == 'D': c -= a
                elif f == 'K':
                    for x in range(max(c, 0), C): g[min(max(r, 0), R - 1)][x] = ' '
                elif f == 'J' and n and n[0] == 2: g = [[' '] * C for _ in range(R)]
                elif f == 'X':
                    for x in range(max(c, 0), min(C, c + a)): g[min(max(r, 0), R - 1)][x] = ' '
                i += m.end(); continue
            m = re.match(r'\x1b[\]P_^][^\x07\x1b]*(\x07|\x1b\\)', t[i:]) or re.match(r'\x1b.', t[i:])
            i += m.end() if m else 1; continue
        if ch == '\r': c = 0
        elif ch == '\n': r += 1
        elif ch == '\b': c -= 1
        elif ch >= ' ':
            if 0 <= r < R and 0 <= c < C: g[r][c] = ch
            c += 1
        if r >= R: g = g[1:] + [[' '] * C]; r = R - 1
        i += 1
    return '\n'.join(''.join(x).rstrip() for x in g)


def plain(b):
    """Быстро: вывод без управляющих кодов, для ожидания нужного текста."""
    t = b.decode('utf-8', 'replace')
    return re.sub(r'\x1b(\[[0-9;?<>=]*[ -/]*[@-~]|[\]P_^][^\x07\x1b]*(\x07|\x1b\\)|.)', ' ', t)


def main():
    if not os.access(GROK, os.X_OK):
        print('error=Grok не установлен'); return 1
    os.makedirs(HOME_DIR, exist_ok=True); os.chdir(HOME_DIR)
    env = dict(os.environ, TERM='xterm-256color', COLUMNS=str(C), LINES=str(R))
    for v in ('AGENTS', 'HOOKS', 'MCPS', 'RULES', 'SKILLS'):
        env['GROK_CLAUDE_%s_ENABLED' % v] = 'false'; env['GROK_CURSOR_%s_ENABLED' % v] = 'false'
    env.update(GROK_TELEMETRY_ENABLED='false', GROK_TELEMETRY_TRACE_UPLOAD='false', DISABLE_TELEMETRY='1')
    pid, fd = pty.fork()
    if pid == 0:
        os.execve(GROK, ['grok', '--minimal', '--no-memory'], env)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', R, C, 0, 0))
    buf = [b'']; nxt = [0.0]

    def pump(sec, until=None):
        end = time.time() + sec
        while time.time() < end:
            ready, _, _ = select.select([fd], [], [], 0.2)
            if ready:
                try: buf[0] += os.read(fd, 65536)
                except OSError: return False
            if until and time.time() >= nxt[0]:
                nxt[0] = time.time() + 0.5
                if re.search(until, plain(buf[0][-200000:])): return True
        return False

    try:
        if not pump(20, r'❯'):
            print('error=окно Grok не открылось'); return 1
        time.sleep(0.5)
        for ch in '/usage': os.write(fd, ch.encode()); time.sleep(0.05)
        time.sleep(0.4); os.write(fd, b'\r')
        if not pump(15, r'(?i)weekly limit|usage limit\s*\(|Resets:'):
            print('error=окно лимита не показалось'); return 1
        pump(1.5)
        screen = render(buf[0])
    finally:
        for key in (b'\x1b', b'\x03', b'\x03'):
            try: os.write(fd, key); time.sleep(0.4)
            except OSError: break
        try: os.kill(pid, signal.SIGTERM); time.sleep(0.5); os.kill(pid, signal.SIGKILL)
        except OSError: pass
        for _ in range(20):
            try:
                if os.waitpid(pid, os.WNOHANG)[0]: break
            except OSError: break
            time.sleep(0.1)
        if os.environ.get('GROK_LIMIT_DEBUG'):
            open(os.path.join(HOME_DIR, 'last-screen.bin'), 'wb').write(buf[0])
    tier = re.search(r'(?i)(\w+) limit \(([^)]+)\)', screen)
    used = re.search(r'(\d{1,3})%', screen[screen.find(tier.group(0)):] if tier else screen)
    resets = re.search(r'Resets:\s*(.+?)\s*│', screen)
    if not used:
        print('error=на экране нет процентов'); return 1
    u = int(used.group(1)); when = resets.group(1) if resets else '?'
    if '--ru' in sys.argv:
        mon = dict(January='января', February='февраля', March='марта', April='апреля', May='мая', June='июня',
                   July='июля', August='августа', September='сентября', October='октября', November='ноября',
                   December='декабря')
        m = re.match(r'(\w+) (\d+), (\d+:\d+)', when)
        when = '%s %s в %s' % (m.group(2), mon.get(m.group(1), m.group(1)), m.group(3)) if m else when
        per = {'weekly': 'недельного', 'daily': 'дневного', 'monthly': 'месячного'}.get(tier.group(1).lower() if tier else '', '')
        print('осталось %d%% %s лимита %s, обнулится %s' % (100 - u, per, tier.group(2) if tier else 'Grok', when))
    else:
        print('used=%d period=%s tier=%s resets=%s' % (u, tier.group(1).lower() if tier else '?',
              tier.group(2) if tier else '?', when))
    return 0


if __name__ == '__main__':
    sys.exit(main())
