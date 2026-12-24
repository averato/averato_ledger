  const label = { operational: 'Operational', degraded: 'Degraded', down: 'Down', unknown: 'Unknown' }
  const headline = { operational: 'All services are working', degraded: 'Some services are slower or partly unavailable',
                     down: 'A service is down', unknown: 'Status not known right now' }
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]))
  const when = (iso) => iso ? new Date(iso).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' }) : ''

  function bars(days) {
    const byDay = new Map(days.map((d) => [d.day, d]))
    const out = []
    for (let i = 89; i >= 0; i--) {
      const t = new Date(Date.now() - i * 86400000)
      const key = t.toLocaleDateString('en-CA', { timeZone: 'Europe/Sofia' })
      const d = byDay.get(key)
      let cls = '', tip = `${key}: no data`
      if (d) {
        cls = d.down > 0 ? 'down' : d.degraded > 0 ? 'degraded' : 'operational'
        tip = `${key}: ${Math.round(100 * d.operational / d.samples)}% operational` +
              (d.degraded ? `, ${d.degraded} min degraded` : '') + (d.down ? `, ${d.down} min down` : '')
      }
      out.push(`<span class="${cls}" title="${esc(tip)}"></span>`)
    }
    return out.join('')
  }

  async function load() {
    try {
      const r = await fetch('status.json', { cache: 'no-store' })
      if (!r.ok) throw new Error(r.status)
      const s = await r.json()
      const b = document.getElementById('banner')
      b.className = 'banner ' + s.overall
      b.textContent = headline[s.overall] || headline.unknown
      document.getElementById('updated').textContent = 'Updated ' + when(s.generated_at)
      document.getElementById('components').innerHTML = s.components.map((c) => `
        <div class="comp">
          <div class="row"><span class="name">${esc(c.name)}</span><span class="state ${c.state}">${label[c.state] || c.state}</span></div>
          <div class="desc">${esc(c.description)}</div>
          ${c.detail ? `<div class="detail">${esc(c.detail)}</div>` : ''}
          <div class="bars">${bars(c.days)}</div>
          <div class="scale"><span>90 days ago</span><span>${c.availability_90d ? esc(c.availability_90d) + '% available' : ''}</span><span>Today</span></div>
        </div>`).join('')
      document.getElementById('incidents').innerHTML = s.incidents.length ? s.incidents.map((i) => `
        <div class="inc">
          <div class="row"><span class="name">${esc(i.title)}</span><span class="state ${i.state === 'resolved' ? 'operational' : i.impact === 'major' ? 'down' : 'degraded'}">${esc(i.state)}</span></div>
          <div class="desc">Started ${when(i.created_at)}${i.resolved_at ? ' · resolved ' + when(i.resolved_at) : ''}</div>
          ${i.updates.map((u) => `<div class="upd"><b>${esc(u.state)}</b> · <span class="desc">${when(u.at)}</span><br>${esc(u.message)}</div>`).join('')}
        </div>`).join('') : '<div class="none">No incidents in the last 14 days.</div>'
    } catch (e) {
      const b = document.getElementById('banner')
      b.className = 'banner unknown'
      b.textContent = 'The status could not be loaded right now'
    }
  }
  load()
  setInterval(load, 60000)
