const bundled = import.meta.glob('./db.json', { eager: true, import: 'default' })

export const bundledDevices = parseDb(Object.values(bundled)[0] ?? { _default: {} })

// The server stores offsets as -0800, and older records lost the + in +0100
export function parseTime(text) {
  if (!text) return null
  const date = new Date(text.replace(/([+\- ])(\d{2})(\d{2})$/, (_, sign, h, m) => `${sign === ' ' ? '+' : sign}${h}:${m}`))
  return Number.isNaN(date.getTime()) ? null : date
}

export function parseDb(db) {
  if (!db || typeof db._default !== 'object' || db._default === null) {
    throw new Error('This file is not a migration db.json.')
  }
  return Object.entries(db._default).map(([id, record]) => {
    const started = parseTime(record.unenrollTime)
    const finished = parseTime(record.deleteTime)
    const minutes = started && finished ? (finished - started) / 60000 : null
    // A missing oldMdm means the Mac left Addigy. Older records have no newMdm: they went between Addigy and Intune
    const oldMdm = record.oldMdm || 'Addigy'
    const newMdm = record.newMdm || { Addigy: 'Intune', Intune: 'Addigy' }[oldMdm] || 'Unknown'
    return {
      id,
      oldMdm,
      newMdm,
      direction: `${oldMdm} → ${newMdm}`,
      user: record.user || 'Unknown',
      serial: record.serial || '',
      uuid: record.uuid || '',
      day: (record.unenrollTime || '').slice(0, 10),
      started,
      finished,
      done: record.deleted === true,
      minutes: minutes !== null && minutes >= 0 ? minutes : null,
    }
  })
}

export function median(values) {
  if (!values.length) return null
  const sorted = [...values].sort((a, b) => a - b)
  const middle = sorted.length >> 1
  return sorted.length % 2 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
}

const DAY = 86400000

export function dailyCounts(devices) {
  const counts = {}
  for (const { day } of devices) if (/^\d{4}-\d{2}-\d{2}$/.test(day)) counts[day] = (counts[day] || 0) + 1
  const days = Object.keys(counts).sort()
  if (!days.length) return []
  const first = Date.parse(days[0])
  const total = Math.round((Date.parse(days.at(-1)) - first) / DAY) + 1
  const step = total > 70 ? 7 : 1
  const bins = Array.from({ length: Math.ceil(total / step) }, (_, i) => ({
    date: new Date(first + i * step * DAY),
    weekly: step === 7,
    count: 0,
  }))
  for (const day of days) bins[Math.floor(Math.round((Date.parse(day) - first) / DAY) / step)].count += counts[day]
  return bins
}

const dateTime = new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric', year: 'numeric', hour: 'numeric', minute: '2-digit' })
const shortDay = new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric', timeZone: 'UTC' })

export const formatDateTime = (date) => (date ? dateTime.format(date) : '')
export const formatDay = (date) => shortDay.format(date)

export function formatMinutes(minutes) {
  if (minutes === null) return ''
  if (minutes < 1) return 'under 1 min'
  const total = Math.round(minutes)
  if (total < 60) return `${total} min`
  if (total < 1440) return `${Math.floor(total / 60)} h ${total % 60} min`
  const hours = Math.round(total / 60)
  return `${Math.floor(hours / 24)} d ${hours % 24} h`
}
