<script setup>
import { computed, ref } from 'vue'
import { formatDateTime, formatMinutes } from '../migration.js'

const props = defineProps({ devices: Array })

const columns = [
  { key: 'user', label: 'User' },
  { key: 'serial', label: 'Serial' },
  { key: 'direction', label: 'Direction' },
  { key: 'done', label: 'Status' },
  { key: 'started', label: 'Left MDM' },
  { key: 'finished', label: 'Finished' },
  { key: 'minutes', label: 'Time taken' },
]
const filters = [
  { key: 'all', label: 'All', test: () => true },
  { key: 'waiting', label: 'Not finished', test: (device) => !device.done },
  { key: 'done', label: 'Finished', test: (device) => device.done },
]

const search = ref('')
const filter = ref('all')
const sort = ref({ key: 'started', descending: true })

const matches = computed(() => {
  const text = search.value.trim().toLowerCase()
  return props.devices.filter((d) => !text || `${d.user} ${d.serial} ${d.uuid} ${d.direction}`.toLowerCase().includes(text))
})
const rows = computed(() => {
  const { key, descending } = sort.value
  return matches.value.filter(filters.find((option) => option.key === filter.value).test).sort((a, b) => {
    if (a[key] === null || b[key] === null) return (a[key] === null) - (b[key] === null)
    const order = typeof a[key] === 'string' ? a[key].localeCompare(b[key]) : a[key] - b[key]
    return descending ? -order : order
  })
})

function sortBy(key) {
  sort.value = { key, descending: sort.value.key === key ? !sort.value.descending : false }
}
function ariaSort(key) {
  if (sort.value.key !== key) return 'none'
  return sort.value.descending ? 'descending' : 'ascending'
}
</script>

<template>
  <section class="panel" aria-labelledby="devices-title">
    <h2 id="devices-title">Macs</h2>
    <div class="controls">
      <input v-model="search" type="search" placeholder="Search user, serial, UUID or MDM" aria-label="Search Macs">
      <div class="filters" role="group" aria-label="Filter by status">
        <button v-for="option in filters" :key="option.key" type="button" :aria-pressed="filter === option.key" @click="filter = option.key">
          {{ option.label }} <span>{{ matches.filter(option.test).length }}</span>
        </button>
      </div>
    </div>
    <div class="table-scroll" tabindex="0" role="region" aria-labelledby="devices-title">
      <table>
        <thead>
          <tr>
            <th v-for="column in columns" :key="column.key" scope="col" :aria-sort="ariaSort(column.key)" :class="{ number: column.key === 'minutes' }">
              <button type="button" @click="sortBy(column.key)">
                {{ column.label }}
                <span v-if="sort.key === column.key" aria-hidden="true">{{ sort.descending ? '↓' : '↑' }}</span>
              </button>
            </th>
          </tr>
        </thead>
        <tbody>
          <tr v-for="device in rows" :key="device.id">
            <th scope="row">{{ device.user }}</th>
            <td class="serial" :title="device.uuid && `UUID ${device.uuid}`">{{ device.serial }}</td>
            <td>{{ device.direction }}</td>
            <td>
              <span class="status" :class="{ done: device.done }">
                <svg viewBox="0 0 16 16" width="16" height="16" aria-hidden="true">
                  <circle cx="8" cy="8" r="7" />
                  <path :d="device.done ? 'M4.8 8.3l2.2 2.2 4.2-4.6' : 'M8 4.4V8l2.4 1.6'" />
                </svg>
                {{ device.done ? 'Finished' : 'Not finished' }}
              </span>
            </td>
            <td>{{ formatDateTime(device.started) }}</td>
            <td>{{ formatDateTime(device.finished) }}</td>
            <td class="number">{{ formatMinutes(device.minutes) }}</td>
          </tr>
        </tbody>
      </table>
      <p v-if="!rows.length" class="no-rows">No Macs match. Try another search or filter.</p>
    </div>
  </section>
</template>
