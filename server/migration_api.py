#!/usr/bin/env python3
from flask import Flask, json, request, redirect
import requests
from tinydb import TinyDB, Query
import hmac
import logging
import os
import re
import sys
import threading
from urllib.parse import quote
from waitress import serve

db = TinyDB('db.json')
db_lock = threading.Lock()
# One Addigy search-and-delete at a time, so two requests for one Mac don't overlap
addigy_lock = threading.Lock()
# One search-and-unenroll at a time per server, for the same reason
mdm_lock = threading.Lock()
api = Flask(__name__)
api.logger.setLevel(logging.INFO)
# waitress configures the root logger, which would print every api.logger line twice
api.logger.propagate = False
ADDIGY_API = "https://api.addigy.com/api/v2"
ADDIGY_API_TOKEN = os.environ.get("ADDIGY_API_TOKEN", "").strip()
ADDIGY_ORG_ID = os.environ.get("ADDIGY_ORG_ID", "").strip()
GRAPH_TENANT_ID = os.environ.get("GRAPH_TENANT_ID", "").strip()
GRAPH_CLIENT_ID = os.environ.get("GRAPH_CLIENT_ID", "").strip()
GRAPH_CLIENT_SECRET = os.environ.get("GRAPH_CLIENT_SECRET", "").strip()
SIMPLEMDM_API_KEY = os.environ.get("SIMPLEMDM_API_KEY", "").strip()
JAMF_URL = os.environ.get("JAMF_URL", "").strip().rstrip('/')
JAMF_CLIENT_ID = os.environ.get("JAMF_CLIENT_ID", "").strip()
JAMF_CLIENT_SECRET = os.environ.get("JAMF_CLIENT_SECRET", "").strip()
FLEET_URL = os.environ.get("FLEET_URL", "").strip().rstrip('/')
FLEET_API_TOKEN = os.environ.get("FLEET_API_TOKEN", "").strip()
ADDIGY_CONFIGURED = bool(ADDIGY_API_TOKEN and ADDIGY_ORG_ID)
GRAPH_CONFIGURED = bool(GRAPH_TENANT_ID and GRAPH_CLIENT_ID and GRAPH_CLIENT_SECRET)
SIMPLEMDM_CONFIGURED = bool(SIMPLEMDM_API_KEY)
JAMF_CONFIGURED = bool(JAMF_URL and JAMF_CLIENT_ID and JAMF_CLIENT_SECRET)
FLEET_CONFIGURED = bool(FLEET_URL and FLEET_API_TOKEN)
if (ADDIGY_API_TOKEN or ADDIGY_ORG_ID) and not ADDIGY_CONFIGURED:
    sys.exit("ADDIGY_API_TOKEN and ADDIGY_ORG_ID must both be set, or both left blank, before starting migration_api.py")
if (GRAPH_TENANT_ID or GRAPH_CLIENT_ID or GRAPH_CLIENT_SECRET) and not GRAPH_CONFIGURED:
    sys.exit("GRAPH_TENANT_ID, GRAPH_CLIENT_ID and GRAPH_CLIENT_SECRET must all be set, or all left blank, before starting migration_api.py")
if (JAMF_URL or JAMF_CLIENT_ID or JAMF_CLIENT_SECRET) and not JAMF_CONFIGURED:
    sys.exit("JAMF_URL, JAMF_CLIENT_ID and JAMF_CLIENT_SECRET must all be set, or all left blank, before starting migration_api.py")
if (FLEET_URL or FLEET_API_TOKEN) and not FLEET_CONFIGURED:
    sys.exit("FLEET_URL and FLEET_API_TOKEN must both be set, or both left blank, before starting migration_api.py")
if JAMF_URL and not JAMF_URL.startswith('https://'):
    sys.exit("JAMF_URL must start with https://")
if FLEET_URL and not FLEET_URL.startswith('https://'):
    sys.exit("FLEET_URL must start with https://")
if not (ADDIGY_CONFIGURED or GRAPH_CONFIGURED or SIMPLEMDM_CONFIGURED or JAMF_CONFIGURED or FLEET_CONFIGURED):
    sys.exit("Set ADDIGY_API_TOKEN and ADDIGY_ORG_ID, or GRAPH_TENANT_ID, GRAPH_CLIENT_ID and GRAPH_CLIENT_SECRET, "
             "or SIMPLEMDM_API_KEY, or JAMF_URL, JAMF_CLIENT_ID and JAMF_CLIENT_SECRET, or FLEET_URL and FLEET_API_TOKEN, "
             "before starting migration_api.py")
# Serials allowed to be retired, one per line; read from the working directory on every request
ALLOWLIST_FILE = 'retire_serials.txt'
# Required: must match API_KEY in migrate.sh
API_KEY = ""
if not API_KEY:
    sys.exit("API_KEY is not set in migration_api.py; set it to the same value as API_KEY in migrate.sh")


@api.before_request
def check_api_key():
    if request.endpoint not in ('unEnrollComputer', 'removeComputer', 'retireComputer', 'finishComputer'):
        return None
    key = request.headers.get('X-API-Key', '')
    if not hmac.compare_digest(key.encode('utf-8'), API_KEY.encode('utf-8')):
        return json.dumps({'success': False}), 401, {'Content-Type': 'application/json'}
    return None


STATUS_PASSWORD = os.environ.get("STATUS_PASSWORD", "")
STATUS_CORS = {'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'Authorization'}

@api.route('/status', methods=['GET', 'OPTIONS'])
def status():
    if request.method == 'OPTIONS':
        return '', 204, STATUS_CORS
    if not STATUS_PASSWORD:
        return json.dumps({'success': False}), 404, {'Content-Type': 'application/json', **STATUS_CORS}
    auth = request.authorization
    password = (auth.password or '') if auth else ''
    if not hmac.compare_digest(password.encode('utf-8'), STATUS_PASSWORD.encode('utf-8')):
        return json.dumps({'success': False}), 401, {'Content-Type': 'application/json',
                                                     'WWW-Authenticate': 'Basic realm="MdmFerry status"',
                                                     **STATUS_CORS}
    with db_lock:
        records = {str(record.doc_id): dict(record) for record in db.all()}
    return json.dumps({'_default': records}), 200, {'Content-Type': 'application/json', **STATUS_CORS}

@api.route('/', methods=['GET'])
def main():
    return "PC load letter...what does that mean"

def addigy_succeeded(response):
    # Only 2xx counts; redirects are not followed
    code = response.status_code
    if 200 <= code < 300:
        api.logger.info('Addigy answered %s', code)
        return True
    hint = ''
    if code in (401, 403):
        hint = ' (the API token is invalid or lacks permission)'
    api.logger.error('Addigy request failed with status %s%s', code, hint)
    return False


def addigy_request(method, path, body=None):
    url = '{0}/o/{1}/{2}'.format(ADDIGY_API, quote(ADDIGY_ORG_ID, safe=''), path)
    try:
        response = requests.request(method, url, headers={'x-api-key': ADDIGY_API_TOKEN}, json=body,
                                    timeout=30, allow_redirects=False)
    except requests.RequestException as e:
        # Only the type: some messages quote the request headers, which hold the token
        api.logger.error('Addigy request failed: %s', type(e).__name__)
        return None
    return response if addigy_succeeded(response) else None


def find_devices(serial):
    """Devices whose serial contains this one, which is what a DELETE would remove. None if unknown."""
    response = addigy_request('POST', 'devices', {
        'query': {'filters': [{'audit_field': 'serial_number', 'operation': 'contains', 'value': serial}]},
        'desired_fact_identifiers': ['serial_number'],
        'page': 1,
        'per_page': 10})
    if response is None:
        return None
    try:
        data = response.json()
        items = data['items']
        total = data['metadata']['total']
        # An empty result may be sent as null
        if items is None and total == 0:
            items = []
        if not isinstance(items, list) or type(total) is not int:
            raise TypeError
        devices = [(item['agentid'], item['facts']['serial_number']['value']) for item in items]
        if not all(isinstance(value, str) for device in devices for value in device):
            raise TypeError
    except (ValueError, KeyError, TypeError):
        api.logger.error('Addigy search returned an unexpected response')
        return None
    return devices, total


def remove_from_addigy(serial, agent_id):
    """Returns (HTTP status, whether a DELETE removed the device). (200, False) means it was already gone.

    DELETE takes a partial serial and removes every match, so it is only sent when the one
    match has exactly this serial and agent ID.
    """
    found = find_devices(serial)
    if found is None:
        return 503, False
    devices, total = found
    if total > 1 or len(devices) > 1:
        api.logger.error('Refused to delete serial %s: it matches %s devices in Addigy', serial, max(total, len(devices)))
        return 409, False
    if total != len(devices):
        api.logger.error('Addigy search returned an unexpected response')
        return 503, False
    if not devices:
        return 200, False
    found_agent_id, found_serial = devices[0]
    if found_serial.upper() != serial.upper() or found_agent_id != agent_id:
        api.logger.error('Refused to delete serial %s: the device in Addigy has serial %s and agent ID %s, request had agent ID %s',
                         serial, found_serial, found_agent_id, agent_id)
        return 409, False
    if addigy_request('DELETE', 'devices/' + quote(serial, safe='')) is None:
        return 503, False
    return 200, True


def mdm_send(system, what, method, url, **kwargs):
    # Only the status code or exception type is logged: messages and bodies can quote the token or secret
    try:
        response = requests.request(method, url, timeout=30, allow_redirects=False, **kwargs)
    except requests.RequestException as e:
        api.logger.error('%s %s failed: %s', system, what, type(e).__name__)
        return None
    code = response.status_code
    if not 200 <= code < 300:
        api.logger.error('%s %s failed with status %s', system, what, code)
        return None
    api.logger.info('%s %s answered %s', system, what, code)
    return response


def graph_request(what, method, path, params=None):
    # Every call fetches its own token; nothing is cached
    token_response = mdm_send('Graph', 'token request', 'POST',
                              'https://login.microsoftonline.com/{0}/oauth2/v2.0/token'.format(quote(GRAPH_TENANT_ID, safe='')),
                              data={'grant_type': 'client_credentials', 'client_id': GRAPH_CLIENT_ID,
                                    'client_secret': GRAPH_CLIENT_SECRET,
                                    'scope': 'https://graph.microsoft.com/.default'})
    if token_response is None:
        return None
    try:
        token = token_response.json()['access_token']
        if not isinstance(token, str) or not token:
            raise TypeError
    except (ValueError, KeyError, TypeError):
        api.logger.error('Graph token response had no access token')
        return None
    return mdm_send('Graph', what, method, 'https://graph.microsoft.com/v1.0' + path,
                    headers={'Authorization': 'Bearer ' + token}, params=params)


def jamf_request(what, method, path, **kwargs):
    # Every call fetches its own token; nothing is cached
    token_response = mdm_send('Jamf', 'token request', 'POST', JAMF_URL + '/api/v1/oauth/token',
                              data={'grant_type': 'client_credentials', 'client_id': JAMF_CLIENT_ID,
                                    'client_secret': JAMF_CLIENT_SECRET})
    if token_response is None:
        return None
    try:
        token = token_response.json()['access_token']
        if not isinstance(token, str) or not token:
            raise TypeError
    except (ValueError, KeyError, TypeError):
        api.logger.error('Jamf token response had no access token')
        return None
    return mdm_send('Jamf', what, method, JAMF_URL + path, headers={'Authorization': 'Bearer ' + token}, **kwargs)


def find_intune_devices(serial):
    """Intune devices with this serial, and whether Graph has more pages. None if unknown."""
    response = graph_request('Intune search', 'GET', '/deviceManagement/managedDevices', params={
        '$filter': "serialNumber eq '{0}'".format(serial),
        '$select': 'id,serialNumber,operatingSystem'})
    if response is None:
        return None
    try:
        data = response.json()
        items = data['value']
        if not isinstance(items, list):
            raise TypeError
        devices = [(item['id'], item['serialNumber'], item['operatingSystem']) for item in items]
        if not all(isinstance(value, str) for device in devices for value in device):
            raise TypeError
    except (ValueError, KeyError, TypeError):
        api.logger.error('Intune search returned an unexpected response')
        return None
    devices = [(device_id, device_serial, operating_system.lower() == 'macos')
               for device_id, device_serial, operating_system in devices]
    return devices, '@odata.nextLink' in data


def find_simplemdm_devices(serial):
    """SimpleMDM devices with this serial, and whether SimpleMDM has more pages. None if unknown."""
    response = mdm_send('SimpleMDM', 'search', 'GET', 'https://a.simplemdm.com/api/v1/devices',
                        auth=(SIMPLEMDM_API_KEY, ''), params={'search': serial, 'limit': 100})
    if response is None:
        return None
    try:
        data = response.json()
        items = data['data']
        has_more = data['has_more']
        if not isinstance(items, list) or type(has_more) is not bool:
            raise TypeError
        devices = []
        for item in items:
            if not isinstance(item, dict) or type(item['id']) is not int:
                raise TypeError
            attributes = item['attributes']
            if not isinstance(attributes, dict):
                raise TypeError
            # A missing value is None
            values = [attributes.get('serial_number'), attributes.get('model_name'), attributes.get('product_name')]
            if not all(value is None or isinstance(value, str) for value in values):
                raise TypeError
            item_serial, model_name, product_name = values
            # The search also matches names, so keep only the exact serial
            if item_serial is not None and item_serial.upper() == serial.upper():
                is_mac = 'mac' in (model_name or '').lower() or 'mac' in (product_name or '').lower()
                devices.append((str(item['id']), item_serial, is_mac))
    except (ValueError, KeyError, TypeError):
        api.logger.error('SimpleMDM search returned an unexpected response')
        return None
    return devices, has_more


def find_jamf_devices(serial):
    """Jamf computers with this serial, and whether Jamf has more pages. None if unknown."""
    # Anything the filter returns with another serial is refused in retire_device
    response = jamf_request('search', 'GET', '/api/v4/computers-inventory',
                            params=[('section', 'GENERAL'), ('section', 'HARDWARE'),
                                    ('filter', 'hardware.serialNumber=="%s"' % serial)])
    if response is None:
        return None
    try:
        data = response.json()
        total = data['totalCount']
        results = data['results']
        if type(total) is not int or not isinstance(results, list) or total < len(results):
            raise TypeError
        devices = []
        for item in results:
            device_id = item['id']
            hardware = item['hardware']
            if not isinstance(device_id, str) or not device_id or not isinstance(hardware, dict):
                raise TypeError
            if not isinstance(hardware['serialNumber'], str):
                raise TypeError
            devices.append((device_id, hardware['serialNumber'], True))
    except (ValueError, KeyError, TypeError):
        api.logger.error('Jamf search returned an unexpected response')
        return None
    return devices, total > len(results)


def find_fleet_devices(serial):
    """Fleet hosts with this serial, and whether Fleet has more pages. None if unknown."""
    response = mdm_send('Fleet', 'search', 'GET', FLEET_URL + '/api/v1/fleet/hosts',
                        headers={'Authorization': 'Bearer ' + FLEET_API_TOKEN}, params={'query': serial, 'per_page': 100})
    if response is None:
        return None
    try:
        hosts = response.json()['hosts']
        if not isinstance(hosts, list):
            raise TypeError
        devices = []
        for host in hosts:
            if not isinstance(host, dict) or type(host['id']) is not int:
                raise TypeError
            host_serial = host['hardware_serial']
            platform_name = host['platform']
            if not isinstance(host_serial, str) or not isinstance(platform_name, str):
                raise TypeError
            # The query is a fuzzy search, so keep only the exact serial
            if host_serial.upper() == serial.upper():
                devices.append((str(host['id']), host_serial, platform_name == 'darwin'))
    except (ValueError, KeyError, TypeError):
        api.logger.error('Fleet search returned an unexpected response')
        return None
    return devices, len(hosts) >= 100


def unenroll_intune_device(device_id):
    return graph_request('Intune retire', 'POST', '/deviceManagement/managedDevices/{0}/retire'.format(quote(device_id, safe=''))) is not None


def unenroll_simplemdm_device(device_id):
    return mdm_send('SimpleMDM', 'unenroll', 'POST',
                    'https://a.simplemdm.com/api/v1/devices/{0}/unenroll'.format(quote(device_id, safe='')),
                    auth=(SIMPLEMDM_API_KEY, '')) is not None


def unenroll_jamf_device(device_id):
    return jamf_request('unenroll', 'POST',
                        '/api/v4/computers-inventory/{0}/remove-mdm-profile'.format(quote(device_id, safe=''))) is not None


def unenroll_fleet_device(device_id):
    return mdm_send('Fleet', 'unenroll', 'DELETE',
                    FLEET_URL + '/api/v1/fleet/hosts/{0}/mdm'.format(quote(device_id, safe='')),
                    headers={'Authorization': 'Bearer ' + FLEET_API_TOKEN}) is not None


MDM_NAMES = ('Addigy', 'Intune', 'SimpleMDM', 'Jamf', 'Fleet')
# Each MDM that can be retired: (configured check, find devices, unenroll device)
RETIRE_MDMS = {
    'Intune': (lambda: GRAPH_CONFIGURED, find_intune_devices, unenroll_intune_device),
    'SimpleMDM': (lambda: SIMPLEMDM_CONFIGURED, find_simplemdm_devices, unenroll_simplemdm_device),
    'Jamf': (lambda: JAMF_CONFIGURED, find_jamf_devices, unenroll_jamf_device),
    'Fleet': (lambda: FLEET_CONFIGURED, find_fleet_devices, unenroll_fleet_device),
}


def serial_allowed(serial):
    try:
        with open(ALLOWLIST_FILE, encoding='utf-8') as allowlist:
            entries = {line.split('#', 1)[0].strip().upper() for line in allowlist}
    except (OSError, ValueError):
        api.logger.error('%s is missing or unreadable', ALLOWLIST_FILE)
        return False
    return serial.upper() in entries


def valid_serial(serial):
    return re.fullmatch(r'[A-Za-z0-9]{8,14}', serial) is not None


def valid_device(serial, agent_id):
    return valid_serial(serial) and bool(agent_id.strip())


def reply(status):
    return json.dumps({'success': status == 200}), status, {'Content-Type': 'application/json'}


# Unenroll


@api.route('/unenroll', methods=['GET'])
def unEnrollComputer():
    serial = request.args['serial']
    uuid = request.args['uuid']
    agentID = request.args['agent_ids']
    user = request.args['user']
    date = request.args['date']
    new_mdm = request.args.get('new_mdm')
    api.logger.info('Got request with %s', uuid)
    if not valid_device(serial, agentID) or not uuid.strip():
        api.logger.error('Rejected unenroll request with an invalid serial or a blank uuid or agent_ids')
        return reply(400)
    if new_mdm is not None and (new_mdm not in MDM_NAMES or new_mdm == 'Addigy'):
        api.logger.error('Rejected unenroll request with an unknown new_mdm')
        return reply(400)
    if not ADDIGY_CONFIGURED:
        api.logger.error('Unenroll refused: the Addigy settings are not configured')
        return reply(503)

    with addigy_lock:
        status, removed = remove_from_addigy(serial, agentID)
        if status == 200:
            with db_lock:
                if removed:
                    # Replace the record of an earlier migration (deleted, or another agent ID)
                    existing = db.get(Query().fragment({'serial': serial}))
                    if existing is None or existing.get('deleted') or existing.get('agentID') != agentID:
                        db.remove(Query().fragment({'serial': serial}))
                        record = {'serial': serial,
                                  'uuid': uuid,
                                  'user': user,
                                  'agentID': agentID,
                                  'unenrollTime': date,
                                  'unenrolled': True,
                                  'deleteTime': '',
                                  'deleted': ''}
                        if new_mdm is not None:
                            record['newMdm'] = new_mdm
                        db.insert(record)
                    elif new_mdm is not None:
                        db.update({'newMdm': new_mdm}, Query().fragment({'serial': serial}))
                elif db.get(Query().fragment({'serial': serial, 'agentID': agentID})) is None:
                    api.logger.error('Serial %s is not in this Addigy organization', serial)
                    status = 404
                elif new_mdm is not None:
                    db.update({'newMdm': new_mdm}, Query().fragment({'serial': serial, 'agentID': agentID}))
    return reply(status)

# Delete


@api.route('/delete', methods=['GET'])
def removeComputer():
    serial = request.args['serial']
    uuid = request.args['uuid']
    agentID = request.args['agent_ids']
    user = request.args['user']
    date = request.args['date']
    new_mdm = request.args.get('new_mdm')
    api.logger.info('Got request with agentID:%s', agentID)
    if not valid_device(serial, agentID):
        api.logger.error('Rejected delete request with an invalid serial or blank agent_ids')
        return reply(400)
    if new_mdm is not None and (new_mdm not in MDM_NAMES or new_mdm == 'Addigy'):
        api.logger.error('Rejected delete request with an unknown new_mdm')
        return reply(400)
    if not ADDIGY_CONFIGURED:
        api.logger.error('Delete refused: the Addigy settings are not configured')
        return reply(503)

    # Already deleted: answer success so a Mac that missed the first response stops retrying
    with db_lock:
        record = db.get(Query().fragment({'serial': serial}))
    if record and record.get('deleted') and record.get('agentID') == agentID:
        return reply(200)

    with addigy_lock:
        status, removed = remove_from_addigy(serial, agentID)
        if status == 200:
            with db_lock:
                # A record of an earlier MDM migration is not this Addigy record: replace it instead of marking it deleted
                Record = Query()
                if db.get((Record.serial == serial) & Record.oldMdm.exists()):
                    db.remove(Query().fragment({'serial': serial}))
                fields = {'agentID': agentID, 'deleteTime': date, 'deleted': True}
                if new_mdm is not None:
                    fields['newMdm'] = new_mdm
                updated = db.update(fields, Query().fragment({'serial': serial}))
                if not updated:
                    if not removed:
                        api.logger.warning('Serial %s is not in this Addigy organization and has no earlier record', serial)
                    record = {'serial': serial,
                              'uuid': uuid,
                              'user': user,
                              'agentID': agentID,
                              'unenrollTime': '',
                              'unenrolled': True,
                              'deleteTime': date,
                              'deleted': True}
                    if new_mdm is not None:
                        record['newMdm'] = new_mdm
                    db.insert(record)
    return reply(status)


# Retire (unenroll from the old MDM)


def retire_device(mdm, serial, uuid, user, date, new_mdm):
    find_devices_in_mdm, unenroll_device = RETIRE_MDMS[mdm][1], RETIRE_MDMS[mdm][2]
    found = find_devices_in_mdm(serial)
    if found is None:
        return 503
    devices, more_pages = found
    if more_pages or len(devices) > 1:
        api.logger.error('Refused to retire serial %s: %s matched %s devices%s', serial, mdm, len(devices),
                         ' and more pages' if more_pages else '')
        return 409
    if not devices:
        with db_lock:
            known = db.get(Query().fragment({'serial': serial, 'oldMdm': mdm})) is not None
        if not known:
            api.logger.error('Serial %s is not in %s and has no %s migration record', serial, mdm, mdm)
            return 404
        api.logger.info('Serial %s is no longer in %s; keeping its record', serial, mdm)
        return 200
    device_id, device_serial, is_mac = devices[0]
    # Logged without the values from the MDM response
    if device_serial.upper() != serial.upper() or not is_mac:
        api.logger.error('Refused to retire serial %s: %s has a different serial or a device that is not a Mac', serial, mdm)
        return 409
    if not unenroll_device(device_id):
        return 503
    with db_lock:
        existing = db.get(Query().fragment({'serial': serial, 'oldMdm': mdm}))
        # An unfinished record keeps its first retire time
        if existing is None or existing.get('deleted'):
            db.remove(Query().fragment({'serial': serial}))
            record = {'serial': serial,
                      'uuid': uuid,
                      'user': user,
                      'agentID': '',
                      'unenrollTime': date,
                      'unenrolled': True,
                      'deleteTime': '',
                      'deleted': '',
                      'oldMdm': mdm}
            if new_mdm is not None:
                record['newMdm'] = new_mdm
            db.insert(record)
        elif new_mdm is not None:
            db.update({'newMdm': new_mdm}, Query().fragment({'serial': serial, 'oldMdm': mdm}))
    return 200


@api.route('/retire', methods=['GET'])
def retireComputer():
    serial = request.args['serial']
    uuid = request.args['uuid']
    user = request.args['user']
    date = request.args['date']
    mdm = request.args.get('mdm', 'Intune')
    new_mdm = request.args.get('new_mdm')
    api.logger.info('Got retire request with %s', uuid)
    if not valid_serial(serial) or not uuid.strip():
        api.logger.error('Rejected retire request with an invalid serial or a blank uuid')
        return reply(400)
    if mdm not in RETIRE_MDMS or (new_mdm is not None and (new_mdm not in MDM_NAMES or new_mdm == mdm)):
        api.logger.error('Rejected retire request with an unknown mdm or new_mdm')
        return reply(400)
    if not RETIRE_MDMS[mdm][0]():
        api.logger.error('Retire refused: the %s settings are not configured', mdm)
        return reply(503)
    if not serial_allowed(serial):
        api.logger.error('Retire refused for serial %s: it is not listed in %s', serial, ALLOWLIST_FILE)
        return reply(403)

    with mdm_lock:
        status = retire_device(mdm, serial, uuid, user, date, new_mdm)
    return reply(status)


# Finish


@api.route('/finish', methods=['GET'])
def finishComputer():
    serial = request.args['serial']
    uuid = request.args['uuid']
    user = request.args['user']
    date = request.args['date']
    mdm = request.args.get('mdm', 'Intune')
    new_mdm = request.args.get('new_mdm')
    api.logger.info('Got finish request with %s', uuid)
    if not valid_serial(serial) or not uuid.strip():
        api.logger.error('Rejected finish request with an invalid serial or a blank uuid')
        return reply(400)
    if mdm not in RETIRE_MDMS or (new_mdm is not None and (new_mdm not in MDM_NAMES or new_mdm == mdm)):
        api.logger.error('Rejected finish request with an unknown mdm or new_mdm')
        return reply(400)

    with db_lock:
        record = db.get(Query().fragment({'serial': serial, 'oldMdm': mdm}))
        if record is None:
            db.remove(Query().fragment({'serial': serial}))
            new_record = {'serial': serial,
                          'uuid': uuid,
                          'user': user,
                          'agentID': '',
                          'unenrollTime': '',
                          'unenrolled': True,
                          'deleteTime': date,
                          'deleted': True,
                          'oldMdm': mdm}
            if new_mdm is not None:
                new_record['newMdm'] = new_mdm
            db.insert(new_record)
        elif not record.get('deleted'):
            fields = {'deleteTime': date, 'deleted': True}
            if new_mdm is not None:
                fields['newMdm'] = new_mdm
            db.update(fields, Query().fragment({'serial': serial, 'oldMdm': mdm}))
    return reply(200)


@api.errorhandler(404)
def handle_404(e):
    return redirect("https://www.youtube.com/watch?v=dQw4w9WgXcQ")


@api.route('/', defaults={'path': ''})
@api.route('/<path:path>')
def catch_all(path):
    return redirect("https://www.youtube.com/watch?v=dQw4w9WgXcQ")


if __name__ == '__main__':
    serve(api, host='0.0.0.0', port=int(os.environ.get('PORT', 80)), threads=16)
