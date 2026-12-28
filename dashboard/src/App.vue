<script setup>
import { computed, ref } from 'vue'
import CrossingProgress from './components/CrossingProgress.vue'
import DailyChart from './components/DailyChart.vue'
import DeviceTable from './components/DeviceTable.vue'
import { bundledDevices, formatDateTime, formatMinutes, median, parseDb } from './migration.js'

const devices = ref(bundledDevices)
const loadError = ref('')
const serverUrl = ref(localStorage.getItem('serverUrl') || '')
const serverPassword = ref('')
const loading = ref(false)

const finished = computed(() => devices.value.filter((device) => device.done).length)
const typicalTime = computed(() => median(devices.value.map((device) => device.minutes).filter((m) => m !== null)))
const lastActivity = computed(() => {
  const times = devices.value.flatMap((device) => [device.started, device.finished]).filter(Boolean)
  return times.length ? new Date(Math.max(...times)) : null
})

async function openFile(event) {
  const [file] = event.target.files
  event.target.value = ''
  if (!file) return
  try {
    devices.value = parseDb(JSON.parse(await file.text()))
    loadError.value = ''
  } catch (error) {
    loadError.value = error instanceof SyntaxError ? 'That file is not valid JSON.' : error.message
  }
}

async function loadFromServer() {
  loading.value = true
  try {
    const url = serverUrl.value.trim().replace(/\/+$/, '')
    // btoa only takes single bytes; the server compares the password as UTF-8
    const credentials = btoa(String.fromCharCode(...new TextEncoder().encode(`:${serverPassword.value}`)))
    let response
    try {
      response = await fetch(`${url}/status`, { headers: { Authorization: `Basic ${credentials}` } })
    } catch {
      throw new Error("Couldn't reach the server. Check the address and that it is running.")
    }
    if (response.status === 401) throw new Error('Wrong password.')
    if (response.status === 404) throw new Error('The server has no status password set. Run setup_server.sh again to set one.')
    if (!response.ok) throw new Error(`The server answered with an error (${response.status}).`)
    devices.value = parseDb(await response.json())
    localStorage.setItem('serverUrl', url)
    loadError.value = ''
  } catch (error) {
    loadError.value = error instanceof SyntaxError ? 'The server did not send valid JSON.' : error.message
  } finally {
    loading.value = false
  }
}
</script>

<template>
  <div class="page">
    <header class="masthead">
      <div>
        <h1>MdmFerry</h1>
        <p>Mac migrations between Addigy and Intune</p>
      </div>
      <label class="button">
        Open db.json
        <input type="file" accept=".json,application/json" @change="openFile">
      </label>
    </header>

    <form class="server" @submit.prevent="loadFromServer">
      <input v-model="serverUrl" type="url" placeholder="https://migrate.example.com" aria-label="Server address" required>
      <input v-model="serverPassword" type="password" placeholder="Status password" aria-label="Status password" autocomplete="off" required>
      <button class="button" :disabled="loading">{{ loading ? 'Loading...' : 'Load from server' }}</button>
    </form>

    <p v-if="loadError" class="notice" role="alert">{{ loadError }}</p>

    <main v-if="devices.length">
      <CrossingProgress :finished="finished" :total="devices.length" />

      <dl class="facts">
        <div>
          <dt>Not finished</dt>
          <dd>{{ (devices.length - finished).toLocaleString() }}</dd>
        </div>
        <div>
          <dt>Typical time to finish</dt>
          <dd>{{ formatMinutes(typicalTime) || 'No data' }}</dd>
        </div>
        <div>
          <dt>Last activity</dt>
          <dd>{{ formatDateTime(lastActivity) || 'No data' }}</dd>
        </div>
      </dl>

      <DailyChart :devices="devices" />
      <DeviceTable :devices="devices" />
    </main>

    <main v-else class="empty">
      <h2>No migrations to show</h2>
      <p>Open the server's <code>/var/lib/mdmferry/db.json</code> to see its Macs here. The file stays in your browser.</p>
    </main>
  </div>
</template>
