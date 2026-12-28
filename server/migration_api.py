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
# One Intune search-and-retire at a time, for the same reason
intune_lock = threading.Lock()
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
ADDIGY_CONFIGURED = bool(ADDIGY_API_TOKEN and ADDIGY_ORG_ID)
GRAPH_CONFIGURED = bool(GRAPH_TENANT_ID and GRAPH_CLIENT_ID and GRAPH_CLIENT_SECRET)
if (ADDIGY_API_TOKEN or ADDIGY_ORG_ID) and not ADDIGY_CONFIGURED:
    sys.exit("ADDIGY_API_TOKEN and ADDIGY_ORG_ID must both be set, or both left blank, before starting migration_api.py")
if (GRAPH_TENANT_ID or GRAPH_CLIENT_ID or GRAPH_CLIENT_SECRET) and not GRAPH_CONFIGURED:
    sys.exit("GRAPH_TENANT_ID, GRAPH_CLIENT_ID and GRAPH_CLIENT_SECRET must all be set, or all left blank, before starting migration_api.py")
if not ADDIGY_CONFIGURED and not GRAPH_CONFIGURED:
    sys.exit("Set ADDIGY_API_TOKEN and ADDIGY_ORG_ID, or GRAPH_TENANT_ID, GRAPH_CLIENT_ID and GRAPH_CLIENT_SECRET, before starting migration_api.py")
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


def graph_send(what, method, url, **kwargs):
    # Only the status code or exception type is logged: messages and bodies can quote the token or secret
    try:
        response = requests.request(method, url, timeout=30, allow_redirects=False, **kwargs)
    except requests.RequestException as e:
        api.logger.error('Graph %s failed: %s', what, type(e).__name__)
        return None
    code = response.status_code
    if not 200 <= code < 300:
        api.logger.error('Graph %s failed with status %s', what, code)
        return None
    api.logger.info('Graph %s answered %s', what, code)
    return response


def graph_request(what, method, path, params=None):
    # Every call fetches its own token; nothing is cached
    token_response = graph_send('token request', 'POST',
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
    return graph_send(what, method, 'https://graph.microsoft.com/v1.0' + path,
                      headers={'Authorization': 'Bearer ' + token}, params=params)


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
    return devices, '@odata.nextLink' in data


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
    api.logger.info('Got request with %s', uuid)
    if not valid_device(serial, agentID) or not uuid.strip():
        api.logger.error('Rejected unenroll request with an invalid serial or a blank uuid or agent_ids')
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
                        db.insert({'serial': serial,
                                   'uuid': uuid,
                                   'user': user,
                                   'agentID': agentID,
                                   'unenrollTime': date,
                                   'unenrolled': True,
                                   'deleteTime': '',
                                   'deleted': ''})
                elif db.get(Query().fragment({'serial': serial, 'agentID': agentID})) is None:
                    api.logger.error('Serial %s is not in this Addigy organization', serial)
                    status = 404
    return reply(status)

# Delete


@api.route('/delete', methods=['GET'])
def removeComputer():
    serial = request.args['serial']
    uuid = request.args['uuid']
    agentID = request.args['agent_ids']
    user = request.args['user']
    date = request.args['date']
    api.logger.info('Got request with agentID:%s', agentID)
    if not valid_device(serial, agentID):
        api.logger.error('Rejected delete request with an invalid serial or blank agent_ids')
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
                # An Intune record is not this Addigy record: replace it instead of marking it deleted
                if db.get(Query().fragment({'serial': serial, 'oldMdm': 'Intune'})):
                    db.remove(Query().fragment({'serial': serial}))
                updated = db.update({'agentID': agentID, 'deleteTime': date, 'deleted': True},
                                    Query().fragment({'serial': serial}))
                if not updated:
                    if not removed:
                        api.logger.warning('Serial %s is not in this Addigy organization and has no earlier record', serial)
                    db.insert({'serial': serial,
                               'uuid': uuid,
                               'user': user,
                               'agentID': agentID,
                               'unenrollTime': '',
                               'unenrolled': True,
                               'deleteTime': date,
                               'deleted': True})
    return reply(status)


# Retire (Intune to Addigy)


def retire_in_intune(serial, uuid, user, date):
    found = find_intune_devices(serial)
    if found is None:
        return 503
    devices, more_pages = found
    if more_pages or len(devices) > 1:
        api.logger.error('Refused to retire serial %s: Intune matched %s devices%s', serial, len(devices),
                         ' and more pages' if more_pages else '')
        return 409
    if not devices:
        with db_lock:
            known = db.get(Query().fragment({'serial': serial, 'oldMdm': 'Intune'})) is not None
        if not known:
            api.logger.error('Serial %s is not in Intune and has no Intune migration record', serial)
            return 404
        api.logger.info('Serial %s is no longer in Intune; keeping its record', serial)
        return 200
    device_id, intune_serial, operating_system = devices[0]
    if intune_serial.upper() != serial.upper() or operating_system.lower() != 'macos':
        api.logger.error('Refused to retire serial %s: Intune has serial %s on %s', serial, intune_serial, operating_system)
        return 409
    if graph_request('Intune retire', 'POST', '/deviceManagement/managedDevices/{0}/retire'.format(quote(device_id, safe=''))) is None:
        return 503
    with db_lock:
        existing = db.get(Query().fragment({'serial': serial, 'oldMdm': 'Intune'}))
        # An unfinished record keeps its first retire time
        if existing is None or existing.get('deleted'):
            db.remove(Query().fragment({'serial': serial}))
            db.insert({'serial': serial,
                       'uuid': uuid,
                       'user': user,
                       'agentID': '',
                       'unenrollTime': date,
                       'unenrolled': True,
                       'deleteTime': '',
                       'deleted': '',
                       'oldMdm': 'Intune'})
    return 200


@api.route('/retire', methods=['GET'])
def retireComputer():
    serial = request.args['serial']
    uuid = request.args['uuid']
    user = request.args['user']
    date = request.args['date']
    api.logger.info('Got retire request with %s', uuid)
    if not valid_serial(serial) or not uuid.strip():
        api.logger.error('Rejected retire request with an invalid serial or a blank uuid')
        return reply(400)
    if not GRAPH_CONFIGURED:
        api.logger.error('Retire refused: the Graph settings are not configured')
        return reply(503)
    if not serial_allowed(serial):
        api.logger.error('Retire refused for serial %s: it is not listed in %s', serial, ALLOWLIST_FILE)
        return reply(403)

    with intune_lock:
        status = retire_in_intune(serial, uuid, user, date)
    return reply(status)


# Finish (Intune to Addigy)


@api.route('/finish', methods=['GET'])
def finishComputer():
    serial = request.args['serial']
    uuid = request.args['uuid']
    user = request.args['user']
    date = request.args['date']
    api.logger.info('Got finish request with %s', uuid)
    if not valid_serial(serial) or not uuid.strip():
        api.logger.error('Rejected finish request with an invalid serial or a blank uuid')
        return reply(400)

    with db_lock:
        record = db.get(Query().fragment({'serial': serial, 'oldMdm': 'Intune'}))
        if record is None:
            db.remove(Query().fragment({'serial': serial}))
            db.insert({'serial': serial,
                       'uuid': uuid,
                       'user': user,
                       'agentID': '',
                       'unenrollTime': '',
                       'unenrolled': True,
                       'deleteTime': date,
                       'deleted': True,
                       'oldMdm': 'Intune'})
        elif not record.get('deleted'):
            db.update({'deleteTime': date, 'deleted': True}, Query().fragment({'serial': serial, 'oldMdm': 'Intune'}))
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
