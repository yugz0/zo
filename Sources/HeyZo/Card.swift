import AppKit
import CoreText
import JavaScriptCore

/// Cartes explicatives, sur le mécanisme observé chez HeyClicky : le modèle écrit un petit programme (c.say, c.rect,
/// c.arrow, c.text, c.button…) qui tourne dans un JSContext isolé (ni réseau, ni fichiers, ni DOM) PENDANT qu'il l'écrit.
/// c.say('…') part tout de suite à la voix ; ce qui est écrit après se trace quand la voix commence cette phrase.
struct CardItem {
    let kind: String
    let o: [String: Any]
    /// Phrase pendant laquelle l'élément se trace (0 = avant toute phrase, tout de suite).
    var beat = 0
    func number(_ key: String) -> CGFloat? { (o[key] as? NSNumber).map { CGFloat($0.doubleValue) } }
    func string(_ key: String) -> String? { (o[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
}

typealias CardRun = (items: [CardItem], says: [(beat: Int, text: String)], error: String?)

/// Le programme d'une carte, exécuté morceau par morceau sur sa file (les const restent visibles d'un morceau à l'autre).
final class CardProgram: @unchecked Sendable {
    static let maxItems = 120
    let queue = DispatchQueue(label: "heyzo.card")
    private var context: JSContext?
    private(set) var error: String?
    private(set) var sayCount = 0
    private var itemCount = 0
    private var newItems: [CardItem] = []
    private var newSays: [(beat: Int, text: String)] = []

    private static let prelude = """
        let __photos = 0
        const __o = (base, o) => Object.assign(base, (o && typeof o === 'object') ? o : {});
        const c = {
          say: (t) => __say(String(t)),
          rect: (x, y, w, h, o) => __add('rect', __o({x, y, w, h}, o)),
          circle: (x, y, r, o) => __add('circle', __o({x, y, r}, o)),
          arrow: (x1, y1, x2, y2, o) => __add('arrow', __o({x1, y1, x2, y2}, o)),
          line: (x1, y1, x2, y2, o) => __add('line', __o({x1, y1, x2, y2}, o)),
          path: (points, o) => __add('path', __o({points: Array.isArray(points) ? points : []}, o)),
          text: (x, y, t, o) => __add('text', __o({x, y, text: String(t)}, o)),
          sticky: (x, y, w, h, t, o) => __add('sticky', __o({x, y, w, h, text: String(t)}, o)),
          photo: (x, y, w, h, query, caption, o) => {
            __add('photo', __o({x, y, w, h, query: String(query), caption: caption == null ? '' : String(caption)}, o))
            return __photos++
          },
          tie: (x, y, photo, o) => __add('tie', __o({x, y, photo}, o)),
          button: (x, y, t, ask) => typeof x === 'number'
            ? __add('button', {x, y, text: String(t), ask: String(ask || t)})
            : __add('button', {text: String(x), ask: String(y || x)}),
        };
        const __t = (t) => t == null ? undefined : String(t);
        let __screen = null
        const __sadd = (k, v) => __add(k, Object.assign(__screen ? {screen: __screen} : {}, v));
        const screen = {
          on: (n) => { __screen = Math.max(1, Math.floor(Number(n)) || 1) },
          ring: (x, y, w, h, label, o) => __sadd('s.ring', __o({x, y, w, h, label: __t(label)}, o)),
          target: (x, y, w, h, label, o) => __sadd('s.target', __o({x, y, w, h, label: __t(label)}, o)),
          frame: (x, y, w, h, label, o) => __sadd('s.frame', __o({x, y, w, h, label: __t(label)}, o)),
          point: (x, y, label, o) => __sadd('s.point', __o({x, y, label: __t(label)}, o)),
          label: (x, y, t) => __sadd('s.label', {x, y, text: String(t)}),
          num: (x, y, n, o) => __sadd('s.num', __o({x, y, n: String(n)}, o)),
          ink: (points, o) => __sadd('s.ink', __o({points: Array.isArray(points) ? points : []}, o)),
          arrow: (x1, y1, x2, y2, label, o) => __sadd('s.arrow', __o({x1, y1, x2, y2, label: __t(label)}, o)),
          connect: (x1, y1, x2, y2, label) => __sadd('s.connect', {x1, y1, x2, y2, label: __t(label)}),
          underline: (x, y, w, o) => __sadd('s.underline', __o({x, y, w}, o)),
          strike: (x, y, w, o) => __sadd('s.strike', __o({x, y, w}, o)),
          check: (x, y, size) => __sadd('s.check', {x, y, size}),
          cross: (x, y, size) => __sadd('s.cross', {x, y, size}),
          write: (x, y, t, o) => __sadd('s.write', __o({x, y, text: String(t)}, o)),
          spotlight: (x, y, w, h, o) => typeof x === 'number' ? __sadd('s.spotlight', __o({x, y, w, h}, o)) : __sadd('s.spotlight', __o({}, x)),
          sticky: (x, y, t, color, o) => __sadd('s.sticky', __o({x, y, text: String(t), color: __t(color)}, o)),
          photo: (...a) => c.photo(...a),
        };
        """

    /// Pièces toutes faites, écrites avec les primitives : le modèle compose des blocs riches sans calculer chaque trait.
    /// Chaque pièce mesure ses textes (même police que l'écran) et renvoie ses ancres (fin de ligne, bas) pour enchaîner.
    /// Une ligne ou une étape peut porter sa phrase (say) : elle est dite au moment où elle se dessine.
    private static let library = """
        const __m = (t, size, w, mono) => __measure(String(t), size || 21, w || 2000, !!mono)
        const __item = (v, keys) => (v && typeof v === 'object' && !Array.isArray(v)) ? v
          : Array.isArray(v) ? Object.fromEntries(keys.map((k, i) => [k, v[i]])) : {[keys[0]]: v}
        const __tones = ['sky', 'butter', 'mint', 'peach', 'lilac', 'rose']
        c.measure = (t, size, w) => { const [mw, mh] = __m(t, size, w); return {w: mw, h: mh} }
        c.dot = (x, y, r, o) => __add('circle', __o({x, y, r: r || 6, solid: true}, o))
        c.badge = (x, y, n, o = {}) => {
          const r = o.r || 14, size = o.size || Math.round(r * 1.35), [, h] = __m(n, size)
          c.circle(x, y, r, {tone: o.tone || 'butter'})
          c.text(x, y - h / 2 + 1, String(n), {size, align: 'center', w: r * 2 + 12, bold: true, fixed: true})
          return {x, y, r}
        }
        c.underline = (x, y, w, o) => c.path([[x, y + 1], [x + w * 0.35, y - 1], [x + w * 0.7, y + 2], [x + w, y]], o)
        c.ring = (x, y, w, h, o) => {
          const cx = x + w / 2, cy = y + h / 2, rx = w / 2 + 10, ry = h / 2 + 8, pts = []
          for (let i = 0; i <= 30; i++) { const a = -2.2 + i * 0.24; pts.push([cx + rx * Math.cos(a) * (1 + i * 0.002), cy + ry * Math.sin(a)]) }
          return c.path(pts, o)
        }
        c.icon = (x, y, name, o) => __add('icon', __o({x, y, name: String(name)}, o))
        c.code = (x, y, w, text, o = {}) => {
          const size = o.size || 15, [, h] = __m(text, size, w - 28, true)
          c.rect(x, y, w, h + 24, {tone: o.tone || 'grey'})
          c.text(x + 14, y + 12, text, {size, w: w - 28, mono: true})
          return {bottom: y + h + 24}
        }
        c.bubble = (x, y, w, text, o = {}) => {
          const size = o.size || 20, [, h] = __m(text, size, w - 32), right = o.side === 'right', bh = h + 22
          c.path(right ? [[x + w - 34, y + bh - 2], [x + w - 6, y + bh + 16], [x + w - 16, y + bh - 2]]
                       : [[x + 16, y + bh - 2], [x + 6, y + bh + 16], [x + 34, y + bh - 2]], {fill: o.tone || 'sky', closed: true})
          c.rect(x, y, w, bh, {tone: o.tone || 'sky'})
          c.text(x + 16, y + 11, text, {size, w: w - 32})
          return {bottom: y + bh + 18, x: x + w, y: y + bh / 2}
        }
        c.timeline = (x, y, rows, o = {}) => {
          const size = o.size || 24, small = o.small || 18, gap = o.gap || 18, w = o.w || 400
          const list = rows.map(r => __item(r, ['when', 'what', 'say']))
          const tops = []; let cy = y
          for (const r of list) {
            const [ww, wh] = __m(r.when, size, w), [dw, dh] = r.what ? __m(r.what, small, w) : [0, 0]
            tops.push({top: cy, wh, dh, end: x + 30 + Math.max(ww, dw) + 12})
            cy += wh + dh + gap
          }
          if (list.length > 1) c.line(x, tops[0].top + tops[0].wh / 2, x, tops[tops.length - 1].top + tops[tops.length - 1].wh / 2, {tone: 'grey'})
          return {rows: list.map((r, i) => {
            const t = tops[i]
            if (r.say) c.say(r.say)
            c.dot(x, t.top + t.wh / 2, 7, {tone: r.tone || o.tone})
            c.text(x + 30, t.top, r.when, {size, w, bold: true})
            if (r.what) c.text(x + 30, t.top + t.wh, r.what, {size: small, w, tone: 'grey'})
            return {x: t.end, y: t.top + (t.wh + t.dh) / 2, top: t.top}
          }), bottom: cy - gap}
        }
        c.steps = (x, y, items, o = {}) => {
          const down = o.dir === 'down', w = o.w || 170, h = o.h || 72, gap = o.gap || (down ? 30 : 46), boxes = []
          items.map(s => __item(s, ['label', 'sub', 'say'])).forEach((s, i) => {
            if (s.say) c.say(s.say)
            const bx = down ? x : x + i * (w + gap), by = down ? y + i * (h + gap) : y
            if (i > 0) {
              const [px, py] = boxes[i - 1]
              if (down) c.arrow(bx + w / 2, py + h + 4, bx + w / 2, by - 4); else c.arrow(px + w + 4, by + h / 2, bx - 4, by + h / 2)
            }
            c.rect(bx, by, w, h, {label: s.label, sub: s.sub, tone: s.tone || (o.tones || __tones)[i % (o.tones || __tones).length]})
            if (o.numbers !== false) c.badge(bx + 2, by + 2, i + 1, {r: 13})
            boxes.push([bx, by, w, h])
          })
          const last = boxes[boxes.length - 1] || [x, y, 0, 0]
          return {boxes, right: last[0] + w, bottom: last[1] + h}
        }
        c.compare = (x, y, w, columns, o = {}) => {
          const n = columns.length, gap = o.gap || 26, cw = (w - gap * (n - 1)) / n, size = o.size || 19
          let bottom = y
          columns.forEach((col, i) => {
            if (col.say) c.say(col.say)
            const cx = x + i * (cw + gap)
            c.rect(cx, y, cw, 52, {label: col.title, tone: col.tone || __tones[i % 6], align: 'center'})
            let ry = y + 70
            for (const row of col.rows || []) {
              const [, rh] = __m(row, size, cw - 22)
              c.dot(cx + 7, ry + rh / 2 - 1, 3.5)
              c.text(cx + 20, ry, row, {size, w: cw - 22})
              ry += rh + 10
            }
            bottom = Math.max(bottom, ry)
          })
          return {bottom}
        }
        c.big = (x, y, value, caption, o = {}) => {
          const size = o.size || 58, [vw, vh] = __m(value, size)
          c.text(x, y, String(value), {size, bold: true, tone: o.tone})
          let bottom = y + vh
          if (caption) { const [, ch] = __m(caption, 19, o.w || 260); c.text(x, bottom - 4, caption, {size: 19, tone: 'grey', w: o.w || 260}); bottom += ch - 4 }
          return {right: x + vw, bottom}
        }
        c.bars = (x, y, w, h, data, o = {}) => {
          const list = data.map(d => __item(d, ['label', 'value', 'say'])), max = Math.max(...list.map(d => +d.value || 0), 1)
          const slot = w / list.length, bw = Math.min(slot * 0.62, 90), base = y + h
          c.line(x - 6, base, x + w, base, {tone: 'grey'})
          list.forEach((d, i) => {
            if (d.say) c.say(d.say)
            const bh = Math.max(4, (h - 34) * (+d.value || 0) / max), bx = x + i * slot + (slot - bw) / 2
            c.rect(bx, base - bh, bw, bh, {tone: d.tone || o.tone || __tones[i % 6]})
            c.text(bx + bw / 2, base - bh - 30, (d.shown ?? d.value) + (o.unit || ''), {size: 21, bold: true, align: 'center', w: slot})
            c.text(bx + bw / 2, base + 6, d.label, {size: 17, align: 'center', w: slot, tone: 'grey'})
          })
          return {bottom: base + 30}
        }
        c.list = (x, y, items, o = {}) => {
          const size = o.size || 21, w = o.w || 420, gap = o.gap || 14, rows = []
          let ry = y
          items.map(t => __item(t, ['text', 'say'])).forEach((it, i) => {
            if (it.say) c.say(it.say)
            const [tw, th] = __m(it.text, size, w - 40)
            if (o.numbered) c.badge(x + 13, ry + Math.min(th, size * 1.3) / 2, i + 1, {r: 13}); else c.dot(x + 8, ry + size * 0.62, 4)
            c.text(x + 36, ry, it.text, {size, w: w - 40, bold: !!it.bold})
            rows.push({x: x + 36 + tw + 12, y: ry + th / 2, top: ry})
            ry += th + gap
          })
          return {rows, bottom: ry - gap}
        }
        c.cycle = (cx, cy, r, items, o = {}) => {
          const n = items.length, w = o.w || 150, h = o.h || 56, pts = []
          const list = items.map(s => __item(s, ['label', 'sub', 'say']))
          list.forEach((s, i) => { const a = -Math.PI / 2 + i * 2 * Math.PI / n; pts.push([cx + r * Math.cos(a), cy + r * Math.sin(a)]) })
          list.forEach((s, i) => {
            if (s.say) c.say(s.say)
            const [px, py] = pts[i]
            c.rect(px - w / 2, py - h / 2, w, h, {label: s.label, sub: s.sub, tone: s.tone || __tones[i % 6], align: 'center'})
            const [qx, qy] = pts[(i + 1) % n], a1 = Math.atan2(qy - cy, qx - cx), a0 = Math.atan2(py - cy, px - cx)
            const from = [cx + (r) * Math.cos(a0 + 0.42), cy + (r) * Math.sin(a0 + 0.42)]
            const to = [cx + (r) * Math.cos(a1 - 0.42), cy + (r) * Math.sin(a1 - 0.42)]
            c.arrow(from[0], from[1], to[0], to[1], {bend: -r * 0.12})
          })
          return {bottom: cy + r + h / 2}
        }
        const __nice = (lo, hi, n) => {
          const raw = (hi - lo || 1) / Math.max(1, n), mag = Math.pow(10, Math.floor(Math.log10(raw)))
          const step = [1, 2, 2.5, 5, 10].map(s => s * mag).find(s => s >= raw) || raw, out = []
          for (let v = Math.ceil(lo / step - 1e-9) * step; v <= hi + step * 1e-9 && out.length < 12; v += step) out.push(+v.toFixed(10))
          return out
        }
        const __num = (v) => String(+(+v).toFixed(2)).replace('.', ',').replace(/\\B(?=(\\d{3})+(?!\\d))/g, ' ')
        c.graph = (x, y, w, h, o = {}) => {
          const [x0, x1] = o.x || [0, 10], [y0, y1] = o.y || [0, 10]
          const yt = Array.isArray(o.yTicks) ? o.yTicks : __nice(y0, y1, o.yTicks || 4)
          const xt = Array.isArray(o.xTicks) ? o.xTicks : __nice(x0, x1, o.xTicks || 5)
          const left = x + Math.max(...yt.map(v => __m(__num(v), 15)[0]), 10) + 14, bottom = y + h - 30, right = x + w, top = y + 10
          const X = a => left + (a - x0) / (x1 - x0 || 1) * (right - left), Y = b => bottom - (b - y0) / (y1 - y0 || 1) * (bottom - top)
          if (o.grid) yt.forEach(v => { if (v !== y0) c.line(left, Y(v), right, Y(v), {tone: 'grey', dashed: true, faint: true}) })
          c.arrow(left, bottom, right + 8, bottom, {tone: 'grey'})
          c.arrow(left, bottom, left, top - 8, {tone: 'grey'})
          xt.forEach(v => { c.line(X(v), bottom, X(v), bottom + 5, {tone: 'grey'}); c.text(X(v), bottom + 8, __num(v), {size: 15, align: 'center', w: 80, tone: 'grey', fixed: true}) })
          yt.forEach(v => { const [tw, th] = __m(__num(v), 15); c.text(left - 10 - tw, Y(v) - th / 2, __num(v), {size: 15, tone: 'grey', fixed: true}) })
          if (o.xLabel) { const [lw] = __m(o.xLabel, 16); c.text(right - lw, bottom - 26, o.xLabel, {size: 16, tone: 'grey', fixed: true}) }
          if (o.yLabel) c.text(left + 10, top - 6, o.yLabel, {size: 16, tone: 'grey', fixed: true})
          const clampY = b => Math.max(y0, Math.min(y1, b))
          return {
            at: (a, b) => ({x: X(a), y: Y(b)}),
            plot: (f, p = {}) => {
              if (p.say) c.say(p.say)
              const fn = typeof f === 'function'
              const pts = (fn ? Array.from({length: 49}, (_, i) => { const a = x0 + (x1 - x0) * i / 48; return [a, +f(a)] })
                              : (Array.isArray(f) ? f : []).map(q => Array.isArray(q) ? q : [q.x, q.y]))
                .filter(q => isFinite(q[0]) && isFinite(q[1])).map(([a, b]) => [X(a), Y(clampY(b))])
              if (!pts.length) return {x: left, y: bottom}
              const tone = p.tone || o.tone
              if (!fn && pts.length <= 8) {
                for (let i = 1; i < pts.length; i++) c.line(pts[i - 1][0], pts[i - 1][1], pts[i][0], pts[i][1], {tone})
                pts.forEach(([px, py]) => c.dot(px, py, 4, {tone}))
              } else c.path(pts, {tone})
              const [lx, ly] = pts[pts.length - 1]
              // Étiquette dans le graphe, calée à droite au-dessus du bout de la courbe (à côté, elle déborde sur la pièce voisine).
              if (p.label) c.text(Math.max(left + 4, lx - __m(p.label, 17)[0] - 6), ly - 30, p.label, {size: 17, bold: true, tone})
              return {x: lx, y: ly}
            },
            point: (a, b, p = {}) => {
              if (p.say) c.say(p.say)
              const px = X(a), py = Y(clampY(b))
              if (p.guides !== false) { c.line(px, py, px, bottom, {tone: 'grey', dashed: true}); c.line(left, py, px, py, {tone: 'grey', dashed: true}) }
              c.dot(px, py, 6, {tone: p.tone || 'rose'})
              if (p.label) c.text(px + 10, py - 28, p.label, {size: 18, bold: true})
              return {x: px, y: py}
            },
            line: (a1, b1, a2, b2, p) => c.line(X(a1), Y(b1), X(a2), Y(b2), p),
            bottom: y + h, right: x + w,
          }
        }
        c.receipt = (x, y, w, rows, o = {}) => {
          const size = o.size || 19, big = size + 3, list = rows.map(r => __item(r, ['label', 'value', 'say']))
          const heights = list.map(r => Math.max(__m(r.label, size, w - 160)[1], size * 1.3))
          const titleH = o.title ? 40 : 0, totalH = o.total ? big * 1.4 + 20 : 0
          const H = 18 + titleH + heights.reduce((s, h) => s + h + 8, 0) + totalH + 12
          c.rect(x, y, w, H, {tone: o.tone || 'grey'})
          let ry = y + 18
          if (o.title) { c.text(x + w / 2, ry, o.title, {size: size + 1, bold: true, align: 'center', w: w - 32}); ry += titleH }
          const out = list.map((r, i) => {
            if (r.say) c.say(r.say)
            const value = String(r.value ?? ''), [vw] = __m(value, size)
            c.text(x + 18, ry, r.label, {size, w: w - 160})
            c.text(x + w - 22 - vw, ry, value, {size, fixed: true})
            const row = {x: x + w, y: ry + heights[i] / 2}
            ry += heights[i] + 8
            return row
          })
          if (o.total) {
            const t = __item(o.total, ['label', 'value', 'say']), value = String(t.value ?? ''), [tw] = __m(value, big)
            if (t.say) c.say(t.say)
            c.line(x + 18, ry + 4, x + w - 18, ry + 4, {tone: 'grey', dashed: true})
            ry += 16
            c.text(x + 18, ry, t.label || 'Total', {size: big, bold: true})
            c.text(x + w - 26 - tw, ry, value, {size: big, bold: true, fixed: true})
          }
          return {rows: out, bottom: y + H, right: x + w}
        }
        c.clipping = (x, y, w, quote, source, o = {}) => {
          const size = o.size || 20, text = '« ' + quote + ' »', [, qh] = __m(text, size, w - 44)
          const H = qh + (source ? 30 : 0) + 30
          if (o.say) c.say(o.say)
          c.rect(x, y, w, H, {tone: o.tone || 'butter'})
          c.line(x + 16, y + 16, x + 16, y + 14 + qh, {tone: 'grey'})
          c.text(x + 28, y + 14, text, {size, w: w - 44})
          if (source) c.text(x + 28, y + 20 + qh, source, {size: 15, tone: 'grey', w: w - 44})
          return {bottom: y + H, right: x + w}
        }
        c.legend = (x, y, items, o = {}) => {
          let lx = x
          items.map(i => __item(i, ['label', 'tone'])).forEach((it, i) => {
            c.dot(lx + 6, y + 11, 6, {tone: it.tone || __tones[i % 6]})
            c.text(lx + 18, y, it.label, {size: o.size || 16, tone: 'grey', fixed: true})
            lx += 18 + __m(it.label, o.size || 16)[0] + 22
          })
          return {right: lx, bottom: y + 24}
        }
        """

    private func begin() -> Bool {
        guard context == nil else { return true }
        guard let context = JSContext() else { error = "moteur JavaScript indisponible"; return false }
        self.context = context
        context.exceptionHandler = { [weak self] _, exception in
            guard let self, self.error == nil, let exception else { return }
            let line = exception.objectForKeyedSubscript("line")?.toInt32() ?? 0
            self.error = "\(exception.toString() ?? "erreur")" + (line > 0 ? " (ligne \(line))" : "")
        }
        let add: @convention(block) (String, JSValue) -> Void = { [weak self] kind, options in
            guard let self, self.itemCount < Self.maxItems else { return }
            self.itemCount += 1
            self.newItems.append(CardItem(kind: kind, o: (options.toDictionary() as? [String: Any]) ?? [:], beat: self.sayCount))
        }
        let say: @convention(block) (String) -> Void = { [weak self] text in
            guard let self else { return }
            let clean = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty else { return }
            self.sayCount += 1
            self.newSays.append((self.sayCount, clean))
        }
        let measure: @convention(block) (String, Double, Double, Bool) -> [Double] = { text, size, width, mono in
            let box = CardStyle.measure(text, size: CGFloat(size), width: CGFloat(width), mono: mono)
            return [Double(box.width), Double(box.height)]
        }
        context.setObject(add, forKeyedSubscript: "__add" as NSString)
        context.setObject(say, forKeyedSubscript: "__say" as NSString)
        context.setObject(measure, forKeyedSubscript: "__measure" as NSString)
        context.evaluateScript(Self.prelude)
        context.evaluateScript(Self.library)
        return true
    }

    /// Exécute des instructions complètes ; renvoie ce qui est apparu depuis l'appel précédent. À appeler sur `queue`.
    func run(_ code: String) -> CardRun {
        if begin(), error == nil, !code.isEmpty { context?.evaluateScript(code) }
        defer { newItems = []; newSays = [] }
        return (newItems, newSays, error)
    }

    /// Programme entier d'un coup (auto-test) ; une carte sans élément dessiné est refusée.
    static func run(_ code: String) -> CardRun {
        let result = CardProgram().run(code)
        return (result.items, result.says, result.error ?? empty(result.items))
    }

    static func empty(_ items: [CardItem]) -> String? {
        items.contains { $0.kind != "button" } ? nil : "carte vide : appelle c.rect, c.arrow, c.text…"
    }

    /// Éléments qui sortent de la zone de dessin (le modèle se corrige mieux quand on le lui dit).
    static func outside(_ items: [CardItem], size: CGSize) -> Int {
        let area = CGRect(origin: .zero, size: size).insetBy(dx: -2, dy: -2)
        return items.filter { item in
            let n = item.number
            switch item.kind {
            case "rect", "sticky":
                guard let x = n("x"), let y = n("y"), let w = n("w"), let h = n("h") else { return false }
                return !area.contains(CGRect(x: x, y: y, width: w, height: h))
            case "circle":
                guard let x = n("x"), let y = n("y"), let r = n("r") else { return false }
                return !area.contains(CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
            case "arrow", "line":
                guard let x1 = n("x1"), let y1 = n("y1"), let x2 = n("x2"), let y2 = n("y2") else { return false }
                return !area.contains(CGPoint(x: x1, y: y1)) || !area.contains(CGPoint(x: x2, y: y2))
            case "text", "icon":
                guard let x = n("x"), let y = n("y") else { return false }
                return !area.contains(CGPoint(x: x, y: y))
            default: return false
            }
        }.count
    }

    /// Boîtes qui se mordent : l'une déborde sur l'autre (de plus de 8 points dans les deux sens) sans la contenir.
    /// Vu le 15/11 : un coin mordu de 50 × 40 se voit tout de suite, un seuil en surface (15 %) le laissait passer.
    /// Une boîte posée dans une autre (case d'un ticket, étiquette d'un schéma) est voulue et ne compte pas.
    static func overlaps(_ items: [CardItem]) -> Int {
        let boxes: [CGRect] = items.compactMap { item in
            let n = item.number
            switch item.kind {
            case "rect", "sticky":
                guard let x = n("x"), let y = n("y"), let w = n("w"), let h = n("h"), w > 4, h > 4 else { return nil }
                return CGRect(x: x, y: y, width: w, height: h)
            case "circle":
                guard let x = n("x"), let y = n("y"), let r = n("r"), r > 1 else { return nil }
                return CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)
            default: return nil
            }
        }
        var count = 0
        for (i, a) in boxes.enumerated() {
            for b in boxes[(i + 1)...] {
                let hit = a.intersection(b)
                guard !hit.isNull, !a.insetBy(dx: -2, dy: -2).contains(b), !b.insetBy(dx: -2, dy: -2).contains(a) else { continue }
                // une pastille (numéro d'étape, point) à cheval sur le coin d'une boîte est voulue
                if [a, b].contains(where: { $0.width <= 40 && $0.height <= 40 }) { continue }
                if hit.width > 8, hit.height > 8 { count += 1 }
            }
        }
        return count
    }

    /// Lit un JSON d'outil encore incomplet : les champs écrits avant code, et le code reçu jusqu'ici.
    static func partial(_ json: String) -> (head: [String: Any], code: String)? {
        guard let key = json.range(of: "\"code\""), let code = Figure3D.partialFigure(json)?.code else { return nil }
        let head = String(json[..<key.lowerBound])
        var fields: [String: Any] = [:]
        for name in ["w", "h", "x", "y", "screen"] {
            if let match = head.range(of: "\"\(name)\"\\s*:\\s*-?[0-9.]+", options: .regularExpression),
               let value = Double(head[match].split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "") {
                fields[name] = NSNumber(value: value)
            }
        }
        for name in ["title", "heading", "subtitle", "paper"] {
            if let match = head.range(of: "\"\(name)\"\\s*:\\s*\"(?:[^\"\\\\]|\\\\.)*\"", options: .regularExpression) {
                let literal = head[match].drop { $0 != ":" }.dropFirst().trimmingCharacters(in: .whitespaces)
                fields[name] = (try? JSONSerialization.jsonObject(with: Data(literal.utf8), options: .fragmentsAllowed)) as? String
            }
        }
        return (fields, code)
    }
}

/// Teintes, polices et habillage des cartes, relevés sur HeyClicky. La couleur du curseur choisit la famille.
enum CardStyle {
    static let ink = hex(0x15171C)
    static let grey = hex(0x6E6E75)
    static let tones: [String: NSColor] = [
        "butter": hex(0xFFE27A), "mint": hex(0xBFEFCF), "peach": hex(0xFFD0BC), "lilac": hex(0xD9D1FB),
        "sky": hex(0xCFE6FF), "rose": hex(0xFFD3DC), "grey": hex(0xE4E3E6),
    ]

    static func hex(_ value: Int, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: alpha)
    }
    static func mix(_ a: NSColor, _ b: NSColor, _ amount: CGFloat) -> NSColor { a.blended(withFraction: amount, of: b) ?? a }
    /// Contour d'une teinte : la même, foncée.
    static func deep(_ tone: NSColor) -> NSColor { mix(tone, .black, 0.42) }

    private static var blue: Bool { AppSettings.cursorColor == .red }
    /// Papier de la carte (rosé avec le curseur rouge, crème avec le jaune).
    static var board: NSColor { blue ? hex(0xF8F0F0) : hex(0xFAF5EA) }
    /// Barre de titre grise lavée de la couleur du curseur.
    static var bar: NSColor { mix(hex(0xE3E2E4), blue ? hex(0xEF0606) : hex(0xFEEA3D), blue ? 0.08 : 0.12) }
    /// Bord de polaroïd.
    static var print: NSColor { blue ? hex(0xF6ECEC) : hex(0xF4EEDF) }
    static var accent: NSColor { blue ? hex(0xEF0606) : hex(0xD4A017) }
    /// Gélule des boutons : haut, milieu, bord.
    static var gel: (top: NSColor, mid: NSColor, low: NSColor, rim: NSColor) {
        blue ? (hex(0xFFF0EE), hex(0xFFA9A2), hex(0xFFBDB6), hex(0x7A0A0A)) : (hex(0xFFF8E2), hex(0xFFDF8A), hex(0xFFE9A8), hex(0x6E4E00))
    }

    private static let registered: Bool = {
        let bundled = Bundle.main.url(forResource: "PatrickHand-Regular", withExtension: "ttf", subdirectory: "Fonts")
        let local = URL(fileURLWithPath: "Resources/Fonts/PatrickHand-Regular.ttf")
        guard let url = bundled ?? (FileManager.default.fileExists(atPath: local.path) ? local : nil) else {
            Log.write("carte : police Patrick Hand introuvable, repli sur Noteworthy")
            return false
        }
        return CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }()

    /// Vitesse du stylo et des pauses pour faire tenir `natural` secondes de traits dans `available`.
    /// Trop chargé : tout accélère ensemble (jusqu'à ×10). Trop vide : stylo 40 % plus lent au plus, pauses 25 %, le reste en repos final.
    static func pace(natural: Double, available: Double) -> (pen: Double, gap: Double) {
        guard natural > 0 else { return (1, 1) }
        let f = available / natural
        return f < 0.8 ? (max(f, 0.1), max(f, 0.1)) : (min(f, 1.4), min(f, 1.25))
    }

    static func mono(_ size: CGFloat) -> NSFont { .monospacedSystemFont(ofSize: size, weight: .regular) }

    /// Taille d'un texte posé sur la carte (même calcul que l'écran), pour que les pièces se rangent seules.
    static func measure(_ text: String, size: CGFloat, width: CGFloat, mono: Bool = false) -> CGSize {
        let string = NSAttributedString(string: text, attributes: [.font: mono ? Self.mono(size) : hand(size)])
        let box = string.boundingRect(with: CGSize(width: width, height: 4000), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return CGSize(width: ceil(box.width), height: ceil(box.height) + 4)
    }

    /// Patrick Hand partout (une seule graisse : le gras est un trait autour des lettres).
    static func hand(_ size: CGFloat) -> NSFont {
        _ = registered
        return NSFont(name: "PatrickHand-Regular", size: size) ?? NSFont(name: "Noteworthy-Light", size: size) ?? .systemFont(ofSize: size)
    }
}

@MainActor final class Card: NSObject {
    static let shared = Card()
    /// Question posée par un bouton de suivi (branché sur Companion.ask dans main.swift).
    var onAsk: ((String) -> Void)?
    private var panel: NSPanel?
    private var view: CardView?
    /// Carte en cours d'écriture : l'appel d'outil qu'elle suit, son programme, la part du code déjà lancée (UTF-16).
    private var live: (id: String, program: CardProgram, fed: Int, failed: Bool)?
    private var finishedID: String?
    private var items: [CardItem] = []
    private var spoke = false
    /// Écran de la carte, et calque plein écran des photos et de leurs flèches (créé à la première photo).
    private var snapshot: ScreenSnapshot?
    private var snapshots: [ScreenSnapshot] = []
    /// Un calque par écran touché (clé : numéro d'écran) ; celui de la carte porte les photos.
    private var scenes: [Int: CardScene] = [:]
    private var scene: CardScene? { snapshot.flatMap { scenes[$0.number] } }
    private var revealed = 0
    private var pending: [CardItem] = []
    /// Visées dédiées (option aim, 3 par réponse au plus) : résultat par jeton, et marques déjà dues qui attendent le leur.
    private var aimed: [Int: CardItem] = [:]
    private var held: [Int: CardItem] = [:]
    private var aimCount = 0
    private var generation = 0
    /// Une seule ligne de temps pour la carte et l'écran : les traits d'une phrase se suivent, où qu'ils soient.
    private let pacer = Pacer()

    /// Dernier dessin réussi, pour le bouton Garder et l'outil garder_dessin : ce que l'outil carte a reçu, l'écran dessous,
    /// les phrases dites, et son dossier une fois gardé. Il survit à l'effacement (« garde le dessin de tout à l'heure »).
    struct Drawing {
        let input: [String: Any]
        let screen: ScreenSnapshot?
        let phrases: [String]
        var saved: URL?
        /// Image du dessin prise juste avant son effacement (fichier temporaire).
        var poster: URL?
        var title: String { [input["heading"], input["title"]].compactMap { $0 as? String }.first { !$0.isEmpty } ?? "Dessin" }
    }
    var lastDrawing: Drawing?
    /// Rejouer un dessin gardé : le prochain dessin est déjà dans ce dossier (pas de doublon par Garder).
    var keptFolder: URL?
    private var phrases: [String] = []

    func close() {
        live = nil
        phrases = []
        generation += 1
        aimed = [:]
        held = [:]
        aimCount = 0
        pacer.reset()
        items = []
        spoke = false
        revealed = 0
        pending = []
        view = nil
        panel?.orderOut(nil)
        panel = nil
        scenes.values.forEach { $0.close() }
        scenes = [:]
        InkBoard.shared.changed()
    }

    /// Effacement au stylo à l'envers (mécanisme HeyClicky) : la carte et ses marques sont détachées tout de suite,
    /// pour qu'un nouveau dessin reparte de zéro pendant que l'ancien s'efface. Renvoie le nombre de marques effacées.
    @discardableResult
    func close(animated: Bool) -> Int {
        // « Garde ce dessin » à la voix arrive après l'effacement (une question efface le dessin) : on photographie avant.
        if hasInk, var drawing = lastDrawing, drawing.saved == nil, drawing.poster == nil {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("heyzo-affiche-\(UUID().uuidString).png")
            if render(to: file) { drawing.poster = file; lastDrawing = drawing }
        }
        guard animated, hasInk else { close(); return 0 }
        let panel = self.panel, view = self.view, scenes = Array(self.scenes.values)
        self.panel = nil
        self.view = nil
        self.scenes = [:]
        close()
        let layers = (scenes.flatMap { $0.root.sublayers ?? [] } + (view?.ink.sublayers ?? [])).filter { !Self.gone($0) }
            .sorted { Self.sequence($0) > Self.sequence($1) }
        let total = InkBoard.unink(layers)
        if let panel {
            DispatchQueue.main.asyncAfter(deadline: .now() + max(total - 0.3, 0)) {
                NSAnimationContext.runAnimationGroup { $0.duration = 0.35; panel.animator().alphaValue = 0 }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + total + 0.1) {
            panel?.orderOut(nil)
            scenes.forEach { $0.close() }
        }
        return layers.count
    }

    /// Croix rouge : la carte s'efface (et les flèches qui partaient d'elle) ; ce qui est posé sur l'écran reste.
    @objc func closeClicked() {
        guard let panel, let view else { return }
        // rien d'autre que la carte et ses flèches : tout s'efface d'un même geste
        if liveLayers.allSatisfy({ $0.value(forKey: "zoKind") as? String == "tie" }) {
            Log.write("carte fermée avec sa croix rouge (\(close(animated: true)) marques)")
            return
        }
        let ties = scenes.values.flatMap { $0.root.sublayers ?? [] }.filter { $0.value(forKey: "zoKind") as? String == "tie" }
        ties.forEach { $0.setValue(true, forKey: "zoGone") }
        self.panel = nil
        self.view = nil
        let layers = (view.ink.sublayers ?? []).sorted { Self.sequence($0) > Self.sequence($1) }
        let total = InkBoard.unink(layers + ties)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(total - 0.3, 0)) {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; panel.animator().alphaValue = 0 },
                                                 completionHandler: { panel.orderOut(nil); ties.forEach { $0.removeFromSuperlayer() } })
        }
        Log.write("carte fermée avec sa croix rouge (\(layers.count) marques, \(liveLayers.count) restent sur l'écran)")
        InkBoard.shared.changed()
    }

    /// Kinds qui restent quand l'écran change (des notes, pas des marques qui visent l'écran).
    private static let notes: Set<String> = ["photo", "tie", "s.sticky", "s.write"]
    private static func sequence(_ layer: CALayer) -> Int { layer.value(forKey: "zoSeq") as? Int ?? 0 }
    private static func gone(_ layer: CALayer) -> Bool { layer.value(forKey: "zoGone") as? Bool ?? false }
    private static func pointing(_ layer: CALayer) -> Bool {
        guard !gone(layer), let kind = layer.value(forKey: "zoKind") as? String else { return false }
        return kind.hasPrefix("s.") && !notes.contains(kind)
    }
    private var liveLayers: [CALayer] { scenes.values.flatMap { $0.root.sublayers ?? [] }.filter { !Self.gone($0) } }

    /// Il reste de l'encre visible (carte ou marques sur l'écran).
    var hasInk: Bool { panel != nil || !liveLayers.isEmpty }
    /// Il reste une carte ou une note (photo, post-it, écriture) : elles survivent à un changement d'écran.
    var hasNotes: Bool { panel != nil || liveLayers.contains { !Self.pointing($0) } }
    /// Cadre de la fenêtre carte à l'écran (la plaque Sources se pose dessous).
    var panelFrame: NSRect? { panel?.frame }
    /// Écran du dessin en cours.
    var screen: NSScreen? { hasInk ? snapshot?.screen : nil }

    /// L'écran a changé : les marques qui le visaient s'effacent au stylo à l'envers, le reste ne bouge pas.
    @discardableResult
    func dropPointing() -> Int {
        let layers = liveLayers.filter(Self.pointing).sorted { Self.sequence($0) > Self.sequence($1) }
        guard !layers.isEmpty else { return 0 }
        layers.forEach { $0.setValue(true, forKey: "zoGone") }
        let total = InkBoard.unink(layers)
        DispatchQueue.main.asyncAfter(deadline: .now() + total + 0.05) {
            layers.forEach { $0.removeFromSuperlayer() }
            InkBoard.shared.changed()
        }
        return layers.count
    }

    private var inkSequence = 0
    /// Numérote les calques que l'élément vient de poser (ordre de tracé, pour effacer le dernier d'abord) et note leur sorte.
    private func tag(_ kind: String) {
        for container in [view?.ink].compactMap({ $0 }) + scenes.values.map(\.root) {
            for layer in container.sublayers ?? [] where layer.value(forKey: "zoSeq") == nil {
                inkSequence += 1
                layer.setValue(inkSequence, forKey: "zoSeq")
                layer.setValue(kind, forKey: "zoKind")
            }
        }
    }

    /// Comme HeyClicky : des marques posées sur l'écran (sans carte) ne restent pas. Elles partent `seconds` après la fin
    /// de la voix, ou dès que tu changes d'app (elles visaient l'ancienne). Une carte, elle, reste jusqu'à sa croix.
    func letMarksGo(after seconds: Double) {
        guard panel == nil, !scenes.isEmpty else { return }
        let current = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.generation == current, self.panel == nil, self.live == nil else { return }
            InkBoard.shared.clear("démo finie après \(Int(seconds)) s", sound: false)
        }
    }

    @objc func buttonClicked(_ sender: NSButton) {
        guard let question = sender.identifier?.rawValue, !question.isEmpty else { return }
        Log.write("carte : bouton « \(question) »")
        onAsk?(question)
    }

    var hasSpoken: Bool { spoke }

    /// La voix commence la phrase `beat` (qui dure environ `seconds`) : ses éléments se tracent sur cette durée.
    func reveal(_ beat: Int, seconds: Double) {
        guard beat > revealed else { return }
        revealed = beat
        Log.write("carte : phrase \(beat), \(pending.filter { $0.beat <= beat }.count) éléments à tracer en \(String(format: "%.1f", seconds)) s")
        let ready = pending.filter { $0.beat <= beat }
        pending.removeAll { $0.beat <= beat }
        pacer.line(seconds: seconds)
        ready.forEach(place)
        pacer.flush()
    }

    /// Calque plein écran, créé au premier dessin hors de la carte.
    private func screenLayer(_ number: Int? = nil) -> CardScene? {
        guard let target = number.flatMap({ n in snapshots.first { $0.number == n } }) ?? snapshot else { return nil }
        if let existing = scenes[target.number] { return existing }
        let created = CardScene(snapshot: target, pacer: pacer)
        scenes[target.number] = created
        panel?.orderFrontRegardless() // la carte reste au-dessus de ce qu'on dessine sur l'écran
        return created
    }

    /// Dessine un élément puis numérote ses calques.
    private func place(_ item: CardItem) {
        draw(placing: item)
        tag(item.kind)
        InkBoard.shared.changed()
    }

    /// Dessine un élément : s.* sur l'écran lui-même, photo et flèche vers elle sur l'écran, le reste dans la carte.
    private func draw(placing item: CardItem) {
        if let token = (item.o["__aim"] as? NSNumber)?.intValue {
            guard let ready = aimed[token] else { held[token] = item; return } // tracée dès que sa visée revient
            return draw(placing: ready)
        }
        if item.kind.hasPrefix("s.") { screenLayer(item.number("screen").map { Int($0) })?.draw(item); return }
        switch item.kind {
        case "photo":
            guard screenLayer() != nil else { return }
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            let card = panel.map { CGRect(x: $0.frame.minX, y: top - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
            scene?.addPhoto(item, avoiding: card)
        case "tie":
            guard let x = item.number("x"), let y = item.number("y"), let photo = item.number("photo"), let view else { return }
            let start = view.tieStart(x, y)
            guard let from = view.global(start.x, start.y) else { return }
            screenLayer()?.addTie(from: from, to: Int(photo), bend: item.number("bend") ?? 40)
        default:
            view?.draw(item)
        }
    }

    /// Un morceau de plus de l'outil carte pendant le flux : fenêtre dès que l'en-tête est écrit, puis chaque instruction complète.
    func feed(id: String, json: String, snapshots: [ScreenSnapshot], onText: @escaping (String) -> Void) {
        guard id != finishedID, let partial = CardProgram.partial(json) else { return }
        if live?.id != id {
            guard open(partial.head, snapshots: snapshots) else { return }
            live = (id, CardProgram(), 0, false)
            Log.write("carte : fenêtre ouverte pendant l'écriture")
        }
        guard let current = live, !current.failed else { return }
        let cut = Figure3D.completeStatements(partial.code)
        guard cut > current.fed, let chunk = String(partial.code.utf16.dropFirst(current.fed).prefix(cut - current.fed)) else { return }
        live?.fed = cut
        let program = current.program
        program.queue.async { [weak self] in
            let result = program.run(chunk)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.live?.id == id else { return }
                    self.apply(result, onText: onText)
                    if let error = result.error { self.live?.failed = true; Log.write("carte : erreur pendant l'écriture (\(error))") }
                }
            }
        }
    }

    /// Exécute l'outil carte : fin du programme commencé pendant le flux, sinon programme entier.
    /// spoke = la voix a déjà dit les phrases c.say (pas besoin de redemander une réponse au modèle).
    func show(input: [String: Any], snapshots: [ScreenSnapshot], id: String,
              onText: @escaping (String) -> Void) async -> (text: String, isError: Bool, spoke: Bool) {
        finishedID = id
        defer { live = nil }
        guard let code = input["code"] as? String, !code.isEmpty else { return ("Il faut code (le programme de la carte).", true, false) }
        let started = Date()
        Log.write("carte : programme\n" + String(code.prefix(2500)))
        var error: String?
        if let current = live, current.id == id, !current.failed, code.utf16.count >= current.fed {
            let rest = String(code.utf16.dropFirst(current.fed)) ?? ""
            let result = await Self.onQueue(current.program, rest)
            apply(result, onText: onText)
            error = result.error ?? CardProgram.empty(items)
            Log.write("carte : \(items.count) éléments, \(current.program.sayCount) phrases, tracée pendant l'écriture, fin en \(Self.seconds(since: started))")
        } else {
            if live?.id == id, spoke { return ("Erreur dans le programme, les premières phrases ont déjà été dites : arrête-toi là.", true, true) }
            close()
            guard open(input, snapshots: snapshots) else { return ("Écran inconnu.", true, false) }
            let program = CardProgram()
            let result = await Self.onQueue(program, code)
            error = result.error ?? CardProgram.empty(result.items)
            if error == nil { apply(result, onText: onText) }
            Log.write("carte : \(result.items.count) éléments, \(result.says.count) phrases d'un coup en \(Self.seconds(since: started))\(error.map { ", erreur \($0)" } ?? "")")
        }
        if let error {
            if !spoke { close() }
            return ("Erreur dans le programme : \(error)", true, spoke)
        }
        let size = view?.area ?? .zero
        Log.write("carte : " + Dictionary(grouping: items, by: \.kind).map { "\($0.key) \($0.value.count)" }.sorted().joined(separator: ", "))
        let buttons = items.filter { $0.kind == "button" }.count
        let onScreen = items.filter { $0.kind.hasPrefix("s.") || $0.kind == "photo" }.count
        var text = view == nil ? "Dessiné sur l'écran : \(onScreen) éléments, pas de carte." : "Carte affichée : \(items.count - buttons - onScreen) éléments, \(buttons) boutons, \(onScreen) sur l'écran."
        let lost = view == nil ? items.filter { !$0.kind.hasPrefix("s.") && $0.kind != "photo" }.count : 0
        if lost > 0 { text += " \(lost) éléments c.* ignorés : sans w et h il n'y a pas de carte." }
        let out = CardProgram.outside(items, size: size)
        if out > 0 { text += " Attention : \(out) éléments dépassent de la zone de \(Int(size.width)) × \(Int(size.height))." }
        if let view, view.grown > 0 { text += " La carte a grandi de \(Int(view.grown)) points vers le bas pour tout contenir." }
        if let view, view.nudged > 0 { text += " \(view.nudged) textes en chevauchaient d'autres et ont été déplacés : laisse plus d'air la prochaine fois." }
        let overlaps = view == nil ? 0 : CardProgram.overlaps(items)
        if overlaps > 0 {
            text += " \(overlaps == 1 ? "Deux boîtes se mordent" : "\(overlaps) paires de boîtes se mordent") (l'une déborde sur l'autre sans la contenir) : écarte-les ou agrandis la carte la prochaine fois."
            Log.write("carte : \(overlaps) paires de boîtes se chevauchent")
        }
        if let view, view.grown > 0 || view.nudged > 0 { Log.write("carte : grandie de \(Int(view.grown)) pt, \(view.nudged) textes déplacés") }
        text += spoke ? " Tes phrases c.say ont été dites : n'écris rien de plus." : " Aucune phrase c.say : explique maintenant en 2 à 4 phrases."
        lastDrawing = Drawing(input: input, screen: snapshot, phrases: phrases, saved: keptFolder, poster: nil)
        keptFolder = nil
        InkBoard.shared.changed() // la pilule Garder apparaît
        return (text, false, spoke)
    }

    /// Une marque d'écran avec aim (description d'une chose sans texte) part tout de suite en visée dédiée,
    /// pendant que la voix n'en est pas encore à sa phrase ; elle porte un jeton jusqu'à ce que la visée revienne.
    private func aiming(_ item: CardItem) -> CardItem {
        guard item.kind.hasPrefix("s."), let what = item.string("aim"), aimCount < 3,
              let x = item.number("x"), let y = item.number("y") else { return item }
        let number = item.number("screen").map { Int($0) }
        guard let target = number.flatMap({ n in snapshots.first { $0.number == n } }) ?? snapshot else { return item }
        aimCount += 1
        let token = items.count, current = generation
        let w = item.number("w") ?? 0, h = item.number("h") ?? 0
        let jpeg = target.jpegData, size = CGSize(width: target.pixelWidth, height: target.pixelHeight)
        Task { @MainActor [weak self] in
            let point = await Aim.locate(what, hint: CGPoint(x: x + w / 2, y: y + h / 2), jpeg: jpeg, pixelSize: size)
            guard let self, self.generation == current else { return }
            var o = item.o
            if let point {
                if item.number("w") != nil { o["x"] = Double(point.x - w / 2); o["y"] = Double(point.y - h / 2) }
                else { o["x"] = Double(point.x); o["y"] = Double(point.y) }
            }
            let ready = CardItem(kind: item.kind, o: o, beat: item.beat)
            self.aimed[token] = ready
            if self.held.removeValue(forKey: token) != nil {
                self.pacer.line(seconds: 0.9)
                self.place(ready)
                self.pacer.flush()
            }
        }
        var o = item.o
        o["__aim"] = token
        return CardItem(kind: item.kind, o: o, beat: item.beat)
    }

    /// Phrases → voix (balise [CARD:n] devant chacune, pour caler le trait sur la phrase), éléments → fenêtre.
    private func apply(_ result: CardRun, onText: (String) -> Void) {
        for say in result.says {
            phrases.append(say.text)
            if !spoke { onText("[POINT:none]\n"); spoke = true }
            onText("[CARD:\(say.beat)] \(say.text)\n")
        }
        for raw in result.items {
            let item = aiming(raw)
            items.append(item)
            if item.beat <= revealed { place(item) } else { pending.append(item) }
        }
        pacer.flush() // éléments arrivés pendant leur phrase : ils se tracent dans le temps qui reste
    }

    /// Ouvre la fenêtre depuis l'en-tête (w, h, title, heading, subtitle, x, y, screen).
    /// Sans w ni h, pas de carte : on ne dessine que sur l'écran (pièces s.*). Faux si l'écran est inconnu.
    private func open(_ head: [String: Any], snapshots: [ScreenSnapshot]) -> Bool {
        func number(_ key: String) -> Double? { (head[key] as? NSNumber)?.doubleValue }
        close()
        lastDrawing = nil // un nouveau dessin commence : Garder visera celui-là, une fois fini
        let screen = (head["screen"] as? NSNumber)?.intValue ?? 1
        snapshot = snapshots.first(where: { $0.number == screen }) ?? snapshots.first
        self.snapshots = snapshots
        guard let w = number("w"), let h = number("h") else { return snapshot != nil }
        let area = CGSize(width: min(max(w, 280), 960), height: min(max(h, 120), 720))
        let heading = head["heading"] as? String
        let view = CardView(area: area, title: (head["title"] as? String) ?? "zo", heading: heading,
                            subtitle: head["subtitle"] as? String, paper: head["paper"] as? String, target: self, pacer: pacer)
        guard let frame = Self.frame(x: number("x"), y: number("y"), size: view.frame.size, screen: screen, snapshots: snapshots) else { return false }
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.appearance = NSAppearance(named: .aqua) // en mode sombre, les textes système devenaient blancs sur papier clair
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = view
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; panel.animator().alphaValue = 1 }, completionHandler: nil)
        self.panel = panel
        self.view = view
        return true
    }

    /// Image de ce qui est dessiné (calque d'écran puis carte) sur fond neutre, sans capturer l'écran : pour vérifier un rendu.
    /// render(in:) ignore les masques : traits et textes y sont entiers, comme à la fin de leur animation.
    func render(to url: URL) -> Bool {
        guard let snapshot else { return false }
        let screen = snapshot.screen.frame
        guard let context = CGContext(data: nil, width: Int(screen.width), height: Int(screen.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.setFillColor(NSColor(white: 0.9, alpha: 1).cgColor)
        context.fill(CGRect(origin: .zero, size: screen.size))
        scene?.root.render(in: context)
        if let panel, let layer = panel.contentView?.layer {
            context.translateBy(x: panel.frame.minX - screen.minX, y: panel.frame.minY - screen.minY)
            layer.render(in: context)
        }
        guard let image = context.makeImage(),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: url)) != nil
    }

    private static func seconds(since date: Date) -> String { String(format: "%.2f s", Date().timeIntervalSince(date)) }

    /// Code lancé sur la file du programme, abandonné au bout de 3 s.
    private static func onQueue(_ program: CardProgram, _ code: String) async -> CardRun {
        await withCheckedContinuation { continuation in
            let once = OnceFlag()
            // shortcut: un programme qui boucle sans fin garde son fil pour toujours (JSC n'a pas de coupure publique) ; on l'abandonne.
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                if once.claim() { continuation.resume(returning: ([], [], "le programme a pris plus de 3 s, simplifie-le")) }
            }
            program.queue.async {
                let result = program.run(code)
                if once.claim() { continuation.resume(returning: result) }
            }
        }
    }

    /// Coin haut gauche en pixels de capture (sinon en haut à droite) → cadre Cocoa, gardé dans l'écran.
    private static func frame(x: Double?, y: Double?, size: CGSize, screen number: Int, snapshots: [ScreenSnapshot]) -> CGRect? {
        guard let snapshot = snapshots.first(where: { $0.number == number }) ?? snapshots.first else { return nil }
        let screenRect = Desktop.rect(of: snapshot.screen)
        var origin = CGPoint(x: screenRect.maxX - size.width - 40, y: screenRect.minY + 60)
        if let x, let y {
            origin = MacControl.point(pixel: CGPoint(x: x, y: y), screenRect: screenRect,
                                      pixelSize: CGSize(width: snapshot.pixelWidth, height: snapshot.pixelHeight))
        }
        origin.x = min(max(origin.x, screenRect.minX + 8), screenRect.maxX - size.width - 8)
        origin.y = min(max(origin.y, screenRect.minY + 30), screenRect.maxY - size.height - 8)
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: origin.x, y: top - origin.y - size.height, width: size.width, height: size.height)
    }
}

/// La fenêtre : barre de titre à deux pastilles, papier quadrillé teinté, titre manuscrit, zone de dessin, rangée de boutons.
final class CardView: NSView {
    private static let header: CGFloat = 28, pad: CGFloat = 24, buttonRow: CGFloat = 50
    private(set) var area: CGSize
    private let canvas = CALayer()
    /// Calque des traits de la carte (pour les effacer au stylo à l'envers).
    var ink: CALayer { canvas }
    private let grid = CAShapeLayer()
    /// Ce qui est posé, en coordonnées du modèle : encre des textes, et formes (avec leur remplissage) que les textes évitent.
    private var texts: [CGRect] = []
    private var shapes: [(rect: CGRect, fill: NSColor?)] = []
    private var rowGels: [NSView] = []
    private(set) var grown: CGFloat = 0, nudged = 0
    private let scale: CGFloat
    private weak var target: Card?
    private let pacer: Pacer
    private var drawn = 0
    private var rowX: CGFloat = 0

    /// Fond du papier, comme HeyClicky : "grid" (défaut), "dots" ou "plain".
    private let paper: String

    init(area: CGSize, title: String, heading: String?, subtitle: String?, paper: String? = nil, target: Card, pacer: Pacer) {
        self.area = area
        self.paper = ["grid", "dots", "plain"].contains(paper ?? "") ? paper! : "grid"
        self.target = target
        self.pacer = pacer
        scale = NSScreen.main?.backingScaleFactor ?? 2
        let headingLayer = heading.map { Self.textLayer($0, font: CardStyle.hand(30), color: CardStyle.ink, width: area.width, align: .left, bold: true) }
        let subtitleLayer = subtitle.map { Self.textLayer($0, font: CardStyle.hand(19), color: CardStyle.grey, width: area.width, align: .left) }
        let headingBlock = (headingLayer?.frame.height ?? 0) + (subtitleLayer?.frame.height ?? 0) + (heading == nil && subtitle == nil ? 0 : 18)
        let total = CGSize(width: area.width + 2 * Self.pad,
                           height: Self.header + Self.pad + headingBlock + area.height + Self.buttonRow + Self.pad / 2)
        super.init(frame: CGRect(origin: .zero, size: total))
        wantsLayer = true
        guard let root = layer else { return }
        root.backgroundColor = CardStyle.board.cgColor
        root.cornerRadius = 10
        root.masksToBounds = true
        root.borderWidth = 1
        root.borderColor = CardStyle.hex(0x2A2A2C, 0.5).cgColor

        Self.lay(grid, size: total, paper: self.paper)
        grid.strokeColor = self.paper == "grid" ? CardStyle.hex(0xE7E7EA).cgColor : nil
        grid.fillColor = self.paper == "dots" ? CardStyle.hex(0xD3D3D8).cgColor : nil
        grid.lineWidth = 1
        root.addSublayer(grid)

        // Barre de titre : pastille rouge (fermer) et verte, titre en minuscules, gris, centré.
        let barY = total.height - Self.header
        let bar = CALayer()
        bar.frame = CGRect(x: 0, y: barY, width: total.width, height: Self.header)
        bar.backgroundColor = CardStyle.bar.cgColor
        root.addSublayer(bar)
        let separator = CALayer()
        separator.frame = CGRect(x: 0, y: barY, width: total.width, height: 0.5)
        separator.backgroundColor = NSColor(white: 0, alpha: 0.1).cgColor
        root.addSublayer(separator)
        for (index, color) in [CardStyle.hex(0xFF736A), CardStyle.hex(0x19C332)].enumerated() {
            let dot = NSButton(title: "", target: index == 0 ? target : nil, action: index == 0 ? #selector(Card.closeClicked) : nil)
            dot.isBordered = false
            dot.wantsLayer = true
            dot.layer?.backgroundColor = color.cgColor
            dot.layer?.cornerRadius = 6
            dot.frame = CGRect(x: 10 + 20 * CGFloat(index), y: barY + Self.header / 2 - 6, width: 12, height: 12)
            dot.setAccessibilityLabel(index == 0 ? "Fermer la carte" : "Carte")
            addSubview(dot)
        }
        let titleLayer = Self.textLayer(title.lowercased(), font: .systemFont(ofSize: 13, weight: .semibold), color: CardStyle.grey,
                                        width: total.width - 140, align: .center)
        titleLayer.frame.origin = CGPoint(x: 70, y: barY + (Self.header - titleLayer.frame.height) / 2)
        root.addSublayer(titleLayer)

        var cursor = barY - Self.pad + 6
        for layer in [headingLayer, subtitleLayer].compactMap({ $0 }) {
            cursor -= layer.frame.height
            layer.frame.origin = CGPoint(x: Self.pad, y: cursor)
            layer.contentsScale = scale
            root.addSublayer(layer)
        }
        titleLayer.contentsScale = scale
        canvas.frame = CGRect(x: Self.pad, y: Self.pad / 2 + Self.buttonRow, width: area.width, height: area.height)
        root.addSublayer(canvas)
    }

    required init?(coder: NSCoder) { nil }

    private static func lay(_ grid: CAShapeLayer, size: CGSize, paper: String) {
        let path = CGMutablePath()
        switch paper {
        case "plain": break
        case "dots":
            for x in stride(from: CGFloat(24), to: size.width, by: 24) {
                for y in stride(from: CGFloat(24), to: size.height, by: 24) { path.addEllipse(in: CGRect(x: x - 1.3, y: y - 1.3, width: 2.6, height: 2.6)) }
            }
        default:
            for x in stride(from: CGFloat(24), to: size.width, by: 24) { path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: size.height)) }
            for y in stride(from: CGFloat(24), to: size.height, by: 24) { path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: size.width, y: y)) }
        }
        grid.path = path
    }

    // MARK: Mise en page après coup

    /// La carte grandit vers le bas pour contenir ce qu'on y dessine (le haut ne bouge pas), dans la limite de l'écran.
    private func ink(_ rect: CGRect) {
        guard rect.maxY > area.height - 6, let window, let screen = window.screen else { return }
        let dy = min(rect.maxY - area.height + 16, window.frame.minY - screen.visibleFrame.minY - 8)
        guard dy > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        area.height += dy
        grown += dy
        for layer in layer?.sublayers ?? [] where layer !== canvas && layer !== grid { layer.position.y += dy }
        canvas.frame.size.height += dy
        for layer in canvas.sublayers ?? [] { layer.position.y += dy }
        for view in subviews where !rowGels.contains(view) { view.frame.origin.y += dy }
        var frame = window.frame
        frame.origin.y -= dy
        frame.size.height += dy
        window.setFrame(frame, display: true)
        Self.lay(grid, size: bounds.size, paper: paper)
        CATransaction.commit()
    }

    /// Un texte libre qui tombe sur un autre texte ou barre une forme glisse à la place libre la plus proche
    /// (5 anneaux × 8 directions, on préfère glisser de côté). Une forme qui l'entoure est son cadre et ne gêne pas.
    private func free(_ rect: CGRect) -> CGRect {
        func band(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: r.minY + r.height * 0.2, width: r.width, height: r.height * 0.6) }
        func clear(_ r: CGRect) -> Bool {
            guard r.minX >= -2, r.maxX <= area.width + 2, r.minY >= -2 else { return false }
            let b = band(r)
            if texts.contains(where: { band($0).insetBy(dx: 1.5, dy: 0.5).intersects(b) }) { return false }
            let core = CGRect(x: r.minX + r.width * 0.1, y: r.minY + r.height * 0.25, width: r.width * 0.8, height: r.height * 0.5)
            for shape in shapes where !shape.rect.insetBy(dx: -2, dy: -2).contains(r) {
                let hit = shape.rect.insetBy(dx: -4, dy: -4).intersection(core)
                if !hit.isNull, hit.width * hit.height > 0.2 * core.width * core.height { return false }
            }
            return true
        }
        if clear(rect) { return rect }
        let stepX = rect.width * 0.35 + 6, stepY = max(10, rect.height * 0.9)
        let directions: [(CGFloat, CGFloat)] = [(1, 0), (-1, 0), (0, 1), (0, -1), (1, 1), (-1, 1), (1, -1), (-1, -1)]
        var offsets: [CGPoint] = []
        for k in 1...5 {
            for (dx, dy) in directions { offsets.append(CGPoint(x: dx * CGFloat(k) * stepX, y: dy * CGFloat(k) * stepY)) }
        }
        offsets.sort { hypot($0.x, $0.y * 1.6) < hypot($1.x, $1.y * 1.6) }
        for offset in offsets where clear(rect.offsetBy(dx: offset.x, dy: offset.y)) {
            nudged += 1
            return rect.offsetBy(dx: offset.x, dy: offset.y)
        }
        return rect
    }

    /// Couleur du fond sous un point : remplissage de la dernière forme pleine qui le contient, sinon le papier.
    private func background(at point: CGPoint) -> NSColor {
        shapes.last { $0.fill != nil && $0.rect.contains(point) }?.fill ?? CardStyle.board
    }

    /// Départ d'un lien vers une photo : juste après la fin réelle des mots écrits sur cette ligne.
    func tieStart(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        let row = texts.filter { abs($0.midY - y) < max($0.height, 20) && $0.minX < x }
        guard let end = row.max(by: { $0.maxX < $1.maxX }) else { return CGPoint(x: x, y: y) }
        return CGPoint(x: end.maxX + 8, y: end.midY)
    }

    // MARK: Temps

    /// Point de la zone de dessin en coordonnées du bureau (points, haut gauche), pour les flèches vers les photos.
    func global(_ x: CGFloat, _ y: CGFloat) -> CGPoint? {
        guard let window else { return nil }
        let screen = window.convertPoint(toScreen: CGPoint(x: canvas.frame.minX + x, y: canvas.frame.minY + area.height - y))
        return CGPoint(x: screen.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - screen.y)
    }

    private func queue(_ duration: Double, advance: Double, last: Bool = false, _ run: @escaping (CFTimeInterval, Double) -> Void) {
        pacer.queue(duration, advance: advance, last: last, run)
    }

    // MARK: Dessin

    /// Coordonnées du modèle (haut gauche, y vers le bas) → calque de la zone (bas gauche).
    private func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: area.height - y) }

    func draw(_ item: CardItem) {
        drawn += 1
        var random = SeededRandom(seed: drawn)
        let n = item.number
        let tone = item.string("tone").flatMap { CardStyle.tones[$0] }
        switch item.kind {
        case "rect":
            guard let x = n("x"), let y = n("y"), let w = n("w"), let h = n("h"), w > 4, h > 4 else { return }
            let rect = CGRect(x: x, y: y, width: w, height: h)
            let outline = Sketch.box(rect, random: &random)
            stroke([outline], color: tone.map(CardStyle.deep) ?? CardStyle.ink, width: 2.4, fill: tone.map { fillLayer(outline, $0) })
            shapes.append((rect, tone))
            ink(rect)
            label(item, in: rect, centered: item.string("align") == "center")
        case "circle":
            guard let x = n("x"), let y = n("y"), let r = n("r"), r > 1 else { return }
            let outline = Sketch.circle(center: CGPoint(x: x, y: y), rx: r, ry: r, random: &random)
            let box = CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)
            ink(box)
            if item.o["solid"] as? Bool == true { fill(outline, tone.map(CardStyle.deep) ?? CardStyle.ink); return }
            stroke([outline], color: tone.map(CardStyle.deep) ?? CardStyle.ink, width: 2.4, fill: tone.map { fillLayer(outline, $0) })
            shapes.append((box, tone))
            label(item, in: box, centered: true)
        case "arrow", "line":
            guard let x1 = n("x1"), let y1 = n("y1"), let x2 = n("x2"), let y2 = n("y2") else { return }
            let shaft = Self.curve(from: CGPoint(x: x1, y: y1), to: CGPoint(x: x2, y: y2), bend: n("bend") ?? 0)
            var strokes = [shaft]
            if item.kind == "arrow", let head = Self.head(shaft) { strokes.append(head) }
            ink(CGRect(x: min(x1, x2), y: min(y1, y2), width: abs(x2 - x1), height: abs(y2 - y1)))
            let faint = item.o["faint"] as? Bool == true // grille d'un graphe : présente sans voler la vedette aux courbes
            let color = tone.map(CardStyle.deep) ?? CardStyle.ink
            stroke(strokes, color: faint ? color.withAlphaComponent(0.35) : color, width: faint ? 1.3 : 2.2, dashed: item.o["dashed"] as? Bool == true)
            if let text = item.string("label") {
                // Libellé au milieu de la courbe, 8 points au-dessus, détouré de la couleur du fond (le trait s'arrête avant les lettres).
                let mid = shaft[shaft.count / 2]
                let ink = CardStyle.measure(text, size: 17, width: 220)
                let spot = free(CGRect(x: mid.x - ink.width / 2, y: mid.y - 8 - ink.height, width: ink.width, height: ink.height))
                texts.append(spot)
                let layer = Self.textLayer(text, font: CardStyle.hand(17), color: CardStyle.grey, width: 220, align: .center, fit: true)
                let corner = p(spot.midX - layer.frame.width / 2, spot.maxY)
                layer.frame.origin = corner
                appear(Self.knockedOut(layer, halo: background(at: CGPoint(x: spot.midX, y: spot.midY)), size: 17), characters: text.count)
            }
        case "path":
            let points = ((item.o["points"] as? [[NSNumber]]) ?? []).compactMap { $0.count >= 2 ? CGPoint(x: $0[0].doubleValue, y: $0[1].doubleValue) : nil }
            guard points.count >= 2 else { return }
            if let fillTone = (item.o["fill"] as? String).flatMap({ CardStyle.tones[$0] }) {
                stroke([points + [points[0]]], color: CardStyle.deep(fillTone), width: 2.4, fill: fillLayer(points, fillTone))
                return
            }
            let curve = Self.smooth(points)
            var strokes = [curve]
            if item.o["arrow"] as? Bool == true, let head = Self.head(curve) { strokes.append(head) }
            stroke(strokes, color: tone.map(CardStyle.deep) ?? CardStyle.accent, width: 2.6)
        case "text":
            guard let x = n("x"), let y = n("y"), let text = item.string("text") else { return }
            let center = item.string("align") == "center"
            let width = n("w") ?? (center ? min(x, area.width - x) * 2 : area.width - x)
            let size = n("size") ?? 21
            let color = item.string("tone") == "grey" ? CardStyle.grey : tone.map(CardStyle.deep) ?? CardStyle.ink
            let mono = item.o["mono"] as? Bool == true
            let layer = Self.textLayer(text, font: mono ? CardStyle.mono(size) : CardStyle.hand(size), color: color,
                                       width: max(width, 40), align: center ? .center : .left, bold: item.o["bold"] as? Bool == true)
            // L'encre réelle (pas la largeur offerte) sert à éviter les chevauchements et à caler les liens vers les photos.
            let measured = CardStyle.measure(text, size: size, width: max(width, 40), mono: mono)
            var spot = CGRect(x: center ? x - measured.width / 2 : x, y: y, width: measured.width, height: measured.height)
            if measured.height < size * 1.9, item.o["fixed"] as? Bool != true { spot = free(spot) } // seuls les textes d'une ligne glissent ; un chiffre de pastille jamais
            texts.append(spot)
            ink(spot)
            let left = spot.minX - (center ? (layer.frame.width - measured.width) / 2 : 0)
            let corner = p(left, spot.minY)
            layer.frame.origin = CGPoint(x: corner.x, y: corner.y - layer.frame.height)
            appear(Self.knockedOut(layer, halo: background(at: CGPoint(x: spot.midX, y: spot.midY)), size: size), characters: text.count)
        case "sticky":
            guard let x = n("x"), let y = n("y"), let w = n("w"), let h = n("h"), w > 20, h > 20 else { return }
            let note = CALayer()
            let origin = p(x, y + h)
            note.frame = CGRect(x: origin.x, y: origin.y, width: w, height: h)
            note.backgroundColor = (tone ?? CardStyle.tones["butter"]!).cgColor
            note.shadowOpacity = 0.16
            note.shadowRadius = 3
            note.shadowOffset = CGSize(width: 0, height: -2)
            note.setAffineTransform(CGAffineTransform(rotationAngle: -2 * .pi / 180))
            let text = Self.textLayer(item.string("text") ?? "", font: CardStyle.hand(n("size") ?? 19), color: CardStyle.ink, width: w - 24, align: .left)
            text.frame.origin = CGPoint(x: 12, y: max(6, h - 12 - text.frame.height))
            note.addSublayer(text)
            shapes.append((CGRect(x: x, y: y, width: w, height: h), tone ?? CardStyle.tones["butter"]!))
            ink(CGRect(x: x, y: y, width: w, height: h))
            appear(note)
        case "icon":
            // Symbole SF de la taille et de la teinte voulues ; un nom inconnu est simplement sauté.
            guard let x = n("x"), let y = n("y"), let name = item.string("name"),
                  let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
            let color = tone.map(CardStyle.deep) ?? CardStyle.ink
            let config = NSImage.SymbolConfiguration(pointSize: n("size") ?? 30, weight: .medium)
                .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
            guard let image = symbol.withSymbolConfiguration(config) else { return }
            let layer = CALayer()
            layer.contents = image
            let corner = p(x, y + image.size.height)
            layer.frame = CGRect(origin: corner, size: image.size)
            shapes.append((CGRect(x: x, y: y, width: image.size.width, height: image.size.height), nil))
            appear(layer)
        case "button":
            addButton(item)
        default: break
        }
    }

    /// Feutre : forme pleine qui s'affine aux deux bouts, révélée par un masque qui suit le trait (effet écrit à la main).
    /// Une flèche se trace fût puis tête ; le remplissage d'une forme fond 0,18 s après le début de son contour.
    private func stroke(_ strokes: [Sketch.Stroke], color: NSColor, width: CGFloat, dashed: Bool = false, fill: CALayer? = nil) {
        var pendingFill = fill
        for (index, line) in strokes.enumerated() where line.count > 1 {
            let points = line.map { p($0.x, $0.y) }
            let length = Sketch.length([line])
            let layer = CAShapeLayer()
            let mask = CAShapeLayer()
            mask.frame = canvas.bounds
            mask.path = Self.path(points, closed: false)
            mask.fillColor = nil
            mask.strokeColor = NSColor.black.cgColor
            mask.lineCap = .round
            mask.lineJoin = .round
            layer.frame = canvas.bounds
            if dashed {
                layer.path = mask.path
                layer.strokeColor = color.cgColor
                layer.fillColor = nil
                layer.lineWidth = width
                layer.lineCap = .round
                layer.lineDashPattern = [8, 5]
                mask.lineWidth = width + 6
            } else {
                layer.path = Sketch.felt(points, width: width)
                layer.fillColor = color.cgColor
                mask.lineWidth = width * 1.6 + 6
            }
            layer.mask = mask
            canvas.addSublayer(layer)
            let head = index > 0 && length < 40
            let duration = head ? 0.16 : Pacer.penDuration(length)
            let thisFill = pendingFill
            pendingFill = nil
            queue(duration, advance: index + 1 < strokes.count ? duration : duration * 0.7) { [weak self] start, real in
                self?.animate(mask, "strokeEnd", duration: real, at: start, curve: Pacer.penCurve)
                if let thisFill { self?.animate(thisFill, "opacity", duration: 0.35, at: start + 0.18) }
            }
        }
    }

    /// Remplissage d'une forme, invisible jusqu'à ce que son contour le lance.
    private func fillLayer(_ outline: Sketch.Stroke, _ color: NSColor) -> CALayer {
        let layer = CAShapeLayer()
        layer.path = Self.path(outline.map { p($0.x, $0.y) }, closed: true)
        layer.fillColor = color.cgColor
        canvas.addSublayer(layer) // visible seulement une fois l'animation posée par le pacer, dans la même transaction
        return layer
    }

    /// Forme pleine sans contour (point plein, aplat) : fondu seul.
    private func fill(_ outline: Sketch.Stroke, _ color: NSColor) {
        let layer = fillLayer(outline, color)
        queue(0.3, advance: 0.06) { [weak self] start, _ in self?.animate(layer, "opacity", duration: 0.3, at: start) }
    }

    /// Texte : écrit de gauche à droite (masque qui s'ouvre), 0,4 s + 15 ms par lettre.
    private func appear(_ layer: CALayer, characters: Int? = nil) {
        layer.contentsScale = scale
        layer.sublayers?.forEach { $0.contentsScale = scale }
        canvas.addSublayer(layer)
        guard let characters else {
            queue(0.3, advance: 0.2) { [weak self] start, real in self?.animate(layer, "opacity", duration: real, at: start) }
            return
        }
        let mask = CALayer()
        mask.anchorPoint = CGPoint(x: 0, y: 0.5)
        mask.frame = layer.bounds.insetBy(dx: -6, dy: -6)
        mask.backgroundColor = NSColor.black.cgColor
        layer.mask = mask
        let n = Double(characters)
        queue(0.4 + 0.015 * n, advance: (0.35 + 0.012 * n) * 0.7) { [weak self] start, real in
            self?.animate(mask, "transform.scale.x", duration: real, at: start)
        }
    }

    /// Libellé d'une boîte : à gauche avec une marge (comme HeyClicky) et centré en hauteur ; sub en gris dessous.
    private func label(_ item: CardItem, in rect: CGRect, centered: Bool) {
        guard let text = item.string("label") else { return }
        let inset: CGFloat = centered ? 8 : 20
        let align: NSTextAlignment = centered ? .center : .left
        // Le texte qui ne tient pas dans la boîte rapetisse (jusqu'à 60 %) au lieu de déborder.
        var size = item.number("size") ?? 22, small: CGFloat = 17
        let width = rect.width - 2 * inset
        func height() -> CGFloat {
            CardStyle.measure(text, size: size, width: width).height + (item.string("sub").map { CardStyle.measure($0, size: small, width: width).height } ?? 0)
        }
        let start = size
        while height() > rect.height - 6, size > start * 0.6 { size -= 1; small = max(13, small - 0.7) }
        let main = Self.textLayer(text, font: CardStyle.hand(size), color: CardStyle.ink, width: width, align: align)
        let detail = item.string("sub").map { Self.textLayer($0, font: CardStyle.hand(small), color: CardStyle.grey, width: width, align: align) }
        let height = main.frame.height + (detail?.frame.height ?? 0)
        let top = p(rect.minX, rect.midY - height / 2).y
        main.frame.origin = CGPoint(x: rect.minX + inset, y: top - main.frame.height)
        let halo = background(at: CGPoint(x: rect.midX, y: rect.midY))
        let measured = CardStyle.measure(text, size: size, width: width)
        texts.append(CGRect(x: centered ? rect.midX - measured.width / 2 : rect.minX + inset, y: rect.midY - height / 2,
                            width: measured.width, height: measured.height))
        appear(Self.knockedOut(main, halo: halo, size: size), characters: text.count)
        if let detail {
            detail.frame.origin = CGPoint(x: rect.minX + inset, y: top - main.frame.height - detail.frame.height)
            appear(Self.knockedOut(detail, halo: halo, size: small), characters: item.string("sub")?.count ?? 0)
        }
    }

    /// Bouton de suivi en gélule de la couleur du curseur, bulle et texte foncé ; à (x, y) ou dans la rangée du bas.
    private func addButton(_ item: CardItem) {
        guard let text = item.string("text") else { return }
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let width = ceil((text as NSString).size(withAttributes: [.font: font]).width) + 50
        let height: CGFloat = 32
        var origin: CGPoint
        if let x = item.number("x"), let y = item.number("y") {
            let corner = p(x, y + height)
            origin = CGPoint(x: canvas.frame.minX + corner.x, y: canvas.frame.minY + corner.y)
        } else {
            guard rowX + width <= area.width else { return }
            origin = CGPoint(x: canvas.frame.minX + rowX, y: canvas.frame.minY - Self.buttonRow + 8)
            rowX += width + 10
        }
        let inRow = item.number("x") == nil
        let gel = NSView(frame: CGRect(origin: origin, size: CGSize(width: width, height: height)))
        gel.wantsLayer = true
        let colors = CardStyle.gel
        let body = CAGradientLayer()
        body.frame = gel.bounds
        body.cornerRadius = height / 2
        body.colors = [colors.mid.cgColor, colors.top.cgColor] // de bas en haut
        body.borderWidth = 1
        body.borderColor = colors.rim.withAlphaComponent(0.28).cgColor
        body.shadowColor = CardStyle.hex(0x1C1E24).cgColor
        body.shadowOpacity = 0.14
        body.shadowRadius = 2.5
        body.shadowOffset = CGSize(width: 0, height: -1.5)
        gel.layer?.addSublayer(body)

        let button = NSButton(title: text, target: target, action: #selector(Card.buttonClicked(_:)))
        button.identifier = NSUserInterfaceItemIdentifier(item.string("ask") ?? text)
        button.isBordered = false
        button.image = NSImage(systemSymbolName: "bubble.left", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        button.imagePosition = .imageLeading
        button.contentTintColor = CardStyle.ink
        button.attributedTitle = NSAttributedString(string: " " + text, attributes: [.font: font, .foregroundColor: CardStyle.ink])
        button.frame = gel.bounds
        gel.addSubview(button)
        gel.alphaValue = 0
        addSubview(gel)
        if inRow { rowGels.append(gel) }
        queue(0.25, advance: 0, last: true) { start, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, start - CACurrentMediaTime())) {
                NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; gel.animator().alphaValue = 1 }, completionHandler: nil)
            }
        }
    }

    // MARK: Géométrie et texte

    private func animate(_ layer: CALayer, _ key: String, duration: Double, at start: CFTimeInterval,
                         curve: CAMediaTimingFunction = CAMediaTimingFunction(name: .easeOut)) {
        Pacer.animate(layer, key, duration: duration, at: start, curve: curve)
    }

    /// Cadre presque droit : coins à peine décalés, bords à peine bombés, départ qui dépasse un peu.
    static func box(_ rect: CGRect, random: inout SeededRandom) -> Sketch.Stroke {
        var corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
        for index in corners.indices {
            corners[index].x += CGFloat(random.next() * 1.6 - 0.8)
            corners[index].y += CGFloat(random.next() * 1.6 - 0.8)
        }
        var stroke: Sketch.Stroke = []
        for index in 0..<4 {
            stroke += curve(from: corners[index], to: corners[(index + 1) % 4], bend: CGFloat(random.next() * 1.6 - 0.8)).dropLast()
        }
        stroke.append(CGPoint(x: corners[0].x + 4, y: corners[0].y + 0.5))
        return stroke
    }

    /// Courbe douce de a à b ; bend = écart du milieu en points (0 = droite).
    static func curve(from a: CGPoint, to b: CGPoint, bend: CGFloat) -> Sketch.Stroke {
        let length = hypot(b.x - a.x, b.y - a.y)
        guard length > 0 else { return [a, b] }
        let control = CGPoint(x: (a.x + b.x) / 2 - (b.y - a.y) / length * bend * 2, y: (a.y + b.y) / 2 + (b.x - a.x) / length * bend * 2)
        let steps = max(8, Int(length / 10))
        return (0...steps).map { index in
            let t = CGFloat(index) / CGFloat(steps), u = 1 - t
            return CGPoint(x: u * u * a.x + 2 * u * t * control.x + t * t * b.x, y: u * u * a.y + 2 * u * t * control.y + t * t * b.y)
        }
    }

    /// Pointe ouverte et fine, dans l'axe de la fin du trait.
    static func head(_ line: Sketch.Stroke, size: CGFloat = 12) -> Sketch.Stroke? {
        guard line.count >= 2, let tip = line.last else { return nil }
        let back = line[max(0, line.count - 4)]
        let angle = atan2(tip.y - back.y, tip.x - back.x)
        let wing = { (offset: CGFloat) in CGPoint(x: tip.x - size * cos(angle + offset), y: tip.y - size * sin(angle + offset)) }
        return [wing(.pi / 7), tip, wing(-.pi / 7)]
    }

    /// Trait à main levée qui passe près des points (lissage de Chaikin, 3 passes).
    static func smooth(_ points: [CGPoint]) -> Sketch.Stroke {
        var line = points
        for _ in 0..<3 where line.count > 2 {
            var next = [line[0]]
            for index in 0..<(line.count - 1) {
                let a = line[index], b = line[index + 1]
                next.append(CGPoint(x: 0.75 * a.x + 0.25 * b.x, y: 0.75 * a.y + 0.25 * b.y))
                next.append(CGPoint(x: 0.25 * a.x + 0.75 * b.x, y: 0.25 * a.y + 0.75 * b.y))
            }
            next.append(line[line.count - 1])
            line = next
        }
        return line
    }

    private static func path(_ points: Sketch.Stroke, closed: Bool) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: points)
        if closed { path.closeSubpath() }
        return path
    }

    /// fit = largeur ajustée au texte, sur fond papier (étiquette de flèche lisible même posée sur le trait).
    static func textLayer(_ string: String, font: NSFont, color: NSColor, width: CGFloat, align: NSTextAlignment,
                          bold: Bool = false, fit: Bool = false) -> CATextLayer {
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if bold { attributes[.strokeWidth] = -2.5; attributes[.strokeColor] = color }
        let text = NSAttributedString(string: string, attributes: attributes)
        let bounds = text.boundingRect(with: CGSize(width: width, height: 2000), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let layer = CATextLayer()
        layer.string = text
        layer.isWrapped = true
        layer.alignmentMode = align == .center ? .center : .left // CATextLayer ignore l'alignement du paragraphe
        layer.contentsScale = 2
        let layerWidth = fit ? min(width, ceil(bounds.width) + 10) : width
        layer.frame = CGRect(x: 0, y: 0, width: layerWidth, height: ceil(bounds.height) + 4)
        if fit { layer.backgroundColor = CardStyle.board.cgColor; layer.cornerRadius = 4 }
        return layer
    }

    /// Texte détouré : un contour de la couleur du fond, de max(5, 0,45 × taille), peint sous les lettres.
    /// Une flèche ou une boîte qui passe derrière s'arrête net avant les mots.
    static func knockedOut(_ text: CATextLayer, halo: NSColor, size: CGFloat) -> CALayer {
        guard let string = text.string as? NSAttributedString else { return text }
        let outline = NSMutableAttributedString(attributedString: string)
        let whole = NSRange(location: 0, length: outline.length)
        outline.addAttributes([.foregroundColor: halo, .strokeColor: halo, .strokeWidth: max(5, 0.45 * size) / size * 100], range: whole)
        let back = CATextLayer()
        back.string = outline
        back.isWrapped = text.isWrapped
        back.alignmentMode = text.alignmentMode
        back.contentsScale = text.contentsScale
        let box = CALayer()
        box.frame = text.frame
        back.frame = box.bounds
        text.frame = box.bounds
        text.backgroundColor = nil
        box.addSublayer(back)
        box.addSublayer(text)
        return box
    }
}

/// Photos de vraies choses (lieu, personne, œuvre), cherchées sur Wikipédia par leur nom : seuls ces mots sortent du Mac.
/// HeyClicky passe par la recherche d'images Brave sur son serveur ; on n'a pas de clé, Wikipédia est l'équivalent gratuit.
enum CardPhotos {
    static func find(_ query: String) async -> URL? {
        for language in ["fr", "en"] {
            var components = URLComponents(string: "https://\(language).wikipedia.org/w/api.php")!
            components.queryItems = [
                .init(name: "action", value: "query"), .init(name: "format", value: "json"), .init(name: "formatversion", value: "2"),
                .init(name: "generator", value: "search"), .init(name: "gsrsearch", value: query), .init(name: "gsrlimit", value: "3"),
                .init(name: "prop", value: "pageimages"), .init(name: "piprop", value: "thumbnail"), .init(name: "pithumbsize", value: "640"),
            ]
            var request = URLRequest(url: components.url!, timeoutInterval: 5)
            request.setValue("HeyZo/0.1 (application personnelle macOS)", forHTTPHeaderField: "User-Agent") // Wikimedia demande un nom d'app
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let url = thumbnail(in: json) else { continue }
            return url
        }
        return nil
    }

    /// Image de la page la mieux classée qui en a une.
    static func thumbnail(in json: [String: Any]) -> URL? {
        let pages = (json["query"] as? [String: Any])?["pages"] as? [[String: Any]] ?? []
        return pages.sorted { ($0["index"] as? Int ?? 99) < ($1["index"] as? Int ?? 99) }
            .compactMap { ($0["thumbnail"] as? [String: Any])?["source"] as? String }
            .first.flatMap(URL.init(string:))
    }
}

/// Calque transparent sur tout l'écran de la carte : polaroïds scotchés et flèches qui partent d'une ligne de la carte.
@MainActor final class CardScene {
    private let panel: NSPanel
    let root: CALayer
    let screenRect: CGRect // bureau, points, haut gauche
    let number: Int // écran de la question (1 = celui de la souris)
    let pixelScale: CGFloat
    let pacer: Pacer
    /// Marques et étiquettes déjà posées (calque, bas gauche) : les étiquettes suivantes les évitent.
    var taken: [CGRect] = []
    var drawn = 0
    private var photos: [Int: CGRect] = [:]
    private var photoCount = 0

    private let jpeg: Data
    /// Luminance de la capture, décodée à la première étiquette ou au premier texte posé sur l'écran.
    lazy var gray: GrayMap? = GrayMap(jpeg: jpeg)

    init(snapshot: ScreenSnapshot, pacer: Pacer) {
        self.pacer = pacer
        jpeg = snapshot.jpegData
        number = snapshot.number
        screenRect = Desktop.rect(of: snapshot.screen)
        pixelScale = screenRect.width / CGFloat(max(snapshot.pixelWidth, 1))
        panel = NSPanel(contentRect: snapshot.screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = NSView(frame: CGRect(origin: .zero, size: snapshot.screen.frame.size))
        view.wantsLayer = true
        root = view.layer ?? CALayer()
        panel.contentView = view
        panel.orderFrontRegardless()
    }

    func close() { panel.orderOut(nil) }

    /// Bureau (haut gauche) → calque du panneau (bas gauche).
    func local(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - screenRect.minX, y: screenRect.maxY - point.y) }

    /// Polaroïd : la photo (x, y, w, h en pixels de capture), un bord, une bande avec le nom et la sous-ligne, un ruban, un peu penché.
    func addPhoto(_ item: CardItem, avoiding card: CGRect?) {
        let id = photoCount
        photoCount += 1
        guard let x = item.number("x"), let y = item.number("y"), let w0 = item.number("w"), let h0 = item.number("h"),
              let query = item.string("query") else { return }
        let w = min(max(w0 * pixelScale, 120), 420), h = min(max(h0 * pixelScale, 90), 420)
        let subtitle = item.string("subtitle")
        let side = max(9, w * 0.055), strip = max(w * 0.24, 46) + (subtitle == nil ? 0 : 22)
        var frame = CGRect(x: screenRect.minX + x * pixelScale - side, y: screenRect.minY + y * pixelScale - side,
                           width: w + 2 * side, height: h + side + strip)
        frame = Self.clear(frame, of: card, photos: Array(photos.values), in: screenRect)
        photos[id] = frame

        let print = CALayer()
        let corner = local(CGPoint(x: frame.minX, y: frame.maxY))
        print.frame = CGRect(origin: corner, size: frame.size)
        print.backgroundColor = CardStyle.print.cgColor
        print.shadowColor = CardStyle.hex(0x1C1E24).cgColor
        print.shadowOpacity = 0.22
        print.shadowRadius = 5
        print.shadowOffset = CGSize(width: 1.5, height: -4)
        print.setAffineTransform(CGAffineTransform(rotationAngle: (item.number("tilt") ?? -2) * .pi / 180))
        let picture = CALayer()
        picture.frame = CGRect(x: side, y: strip, width: w, height: h)
        picture.backgroundColor = CardStyle.hex(0xDCDCE0).cgColor
        picture.contentsGravity = .resizeAspectFill
        picture.masksToBounds = true
        print.addSublayer(picture)
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        var bottom = strip
        for (text, size, color) in [(item.string("caption"), CGFloat(28), CardStyle.ink), (subtitle, CGFloat(19), CardStyle.grey)] {
            guard let text else { continue }
            let layer = CardView.textLayer(text, font: CardStyle.hand(size), color: color, width: frame.width - 2 * side, align: .center)
            bottom -= layer.frame.height + (size > 20 ? 8 : 0)
            layer.frame.origin = CGPoint(x: side, y: bottom)
            layer.contentsScale = scale
            print.addSublayer(layer)
        }
        let tape = CALayer()
        tape.frame = CGRect(x: frame.width / 2 - min(w * 0.21, 40), y: frame.height - 10, width: min(w * 0.42, 80), height: 18)
        tape.backgroundColor = CardStyle.tones["peach"]!.withAlphaComponent(0.75).cgColor
        tape.setAffineTransform(CGAffineTransform(rotationAngle: 3 * .pi / 180))
        print.addSublayer(tape)
        root.addSublayer(print)
        pacer.queue(0.3, advance: 0.2) { start, real in Pacer.animate(print, "opacity", duration: real, at: start) }
        taken.append(CGRect(origin: corner, size: frame.size)) // les étiquettes d'écran évitent les photos

        let started = Date()
        Task { @MainActor in
            guard let url = await CardPhotos.find(query),
                  let (data, _) = try? await URLSession.shared.data(from: url), let image = NSImage(data: data) else {
                Log.write("carte : pas de photo pour « \(query) »")
                return
            }
            Log.write("carte : photo « \(query) » en \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
            picture.contents = image
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.duration = 0.35
            picture.add(fade, forKey: "fade")
        }
    }

    /// Range une photo : hors de la carte (du côté où il y a la place), sous les photos qu'elle chevauche, dans l'écran.
    nonisolated static func clear(_ start: CGRect, of card: CGRect?, photos: [CGRect], in screen: CGRect) -> CGRect {
        var frame = start
        func keepInside() {
            frame.origin.x = min(max(frame.minX, screen.minX + 8), screen.maxX - frame.width - 8)
            frame.origin.y = min(max(frame.minY, screen.minY + 30), screen.maxY - frame.height - 8)
        }
        keepInside()
        if let card, frame.intersects(card.insetBy(dx: -16, dy: -16)) {
            let right = screen.maxX - card.maxX, left = card.minX - screen.minX
            frame.origin.x = right >= frame.width + 40 || right >= left ? card.maxX + 32 : card.minX - 32 - frame.width
            keepInside()
        }
        for _ in 0..<6 {
            guard let other = photos.first(where: { $0.intersects(frame.insetBy(dx: -10, dy: -10)) }) else { break }
            frame.origin.y = other.maxY + 24
            if frame.maxY > screen.maxY - 8 { frame.origin.y = screen.minY + 30; frame.origin.x = other.minX - frame.width - 24 }
            keepInside()
        }
        return frame
    }

    /// Flèche courbe de la couleur du curseur, d'un point de la carte jusqu'au bord le plus proche de la photo.
    func addTie(from start: CGPoint, to id: Int, bend: CGFloat) {
        guard let frame = photos[id] else { return }
        let inner = frame.insetBy(dx: -8, dy: -8)
        var end = CGPoint(x: min(max(start.x, inner.minX), inner.maxX), y: min(max(start.y, inner.minY), inner.maxY))
        if inner.contains(start) { end = CGPoint(x: inner.minX, y: inner.midY) }
        let curve = CardView.curve(from: local(start), to: local(end), bend: -bend)
        let layer = CAShapeLayer()
        let path = CGMutablePath()
        path.addLines(between: curve)
        if let head = CardView.head(curve) { path.addLines(between: head) }
        layer.path = path
        layer.strokeColor = CardStyle.accent.cgColor
        layer.fillColor = nil
        layer.lineWidth = 2.2
        layer.lineCap = .round
        layer.lineJoin = .round
        root.addSublayer(layer)
        let length = Sketch.length([curve])
        pacer.queue(Pacer.penDuration(length), advance: Pacer.penDuration(length) * 0.7) { start, real in
            Pacer.animate(layer, "strokeEnd", duration: real, at: start, curve: Pacer.penCurve)
        }
    }
}

extension Sketch {
    /// Contour d'un trait de feutre : pression de 35 % à 100 % sur les rampes d'entrée et de sortie, largeur qui ondule de ±6 %.
    static func felt(_ points: [CGPoint], width: CGFloat) -> CGPath {
        var distances: [CGFloat] = [0]
        for (a, b) in zip(points, points.dropFirst()) { distances.append(distances.last! + hypot(b.x - a.x, b.y - a.y)) }
        let total = max(distances.last ?? 0, 0.001)
        let ramp = min(total * 0.3, width * 5)
        var left: [CGPoint] = [], right: [CGPoint] = []
        for index in points.indices {
            let a = points[max(index - 1, 0)], b = points[min(index + 1, points.count - 1)]
            let d = max(hypot(b.x - a.x, b.y - a.y), 0.001)
            let normal = CGPoint(x: -(b.y - a.y) / d, y: (b.x - a.x) / d)
            let s = distances[index]
            let edge = min(s, total - s)
            let pressure = ramp > 0 && edge < ramp ? 0.35 + 0.65 * edge / ramp : 1
            let half = width / 2 * pressure * (1 + 0.06 * sin(2 * .pi * s / 7))
            left.append(CGPoint(x: points[index].x + normal.x * half, y: points[index].y + normal.y * half))
            right.append(CGPoint(x: points[index].x - normal.x * half, y: points[index].y - normal.y * half))
        }
        let path = CGMutablePath()
        path.addLines(between: left + right.reversed())
        path.closeSubpath()
        return path
    }
}
