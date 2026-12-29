"""Tests for migration_api.py. Run with: python3 -m unittest test_migration_api"""
import importlib.util
import os
import tempfile
import unittest
from unittest import mock

import requests

SOURCE = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'migration_api.py')
KEY = 'test-key'
TOKEN = 'dummy-token'
GRAPH_SECRET = 'graph-secret'
GRAPH_TOKEN = 'graph-access-token'
ADDIGY_NAMES = ('ADDIGY_API_TOKEN', 'ADDIGY_ORG_ID')
GRAPH_NAMES = ('GRAPH_TENANT_ID', 'GRAPH_CLIENT_ID', 'GRAPH_CLIENT_SECRET')
ADDIGY_ENV = {'ADDIGY_API_TOKEN': TOKEN, 'ADDIGY_ORG_ID': 'org/1'}
GRAPH_ENV = {'GRAPH_TENANT_ID': 'tenant-1', 'GRAPH_CLIENT_ID': 'client-1', 'GRAPH_CLIENT_SECRET': GRAPH_SECRET}
ENV = {**ADDIGY_ENV, **GRAPH_ENV}
SIMPLEMDM_SECRET = 'simplemdm-secret'
JAMF_SECRET = 'jamf-secret'
JAMF_TOKEN = 'jamf-access-token'
FLEET_TOKEN = 'fleet-token'
SIMPLEMDM_ENV = {'SIMPLEMDM_API_KEY': SIMPLEMDM_SECRET}
JAMF_ENV = {'JAMF_URL': 'https://jamf.example.com/', 'JAMF_CLIENT_ID': 'jamf-client', 'JAMF_CLIENT_SECRET': JAMF_SECRET}
FLEET_ENV = {'FLEET_URL': 'https://fleet.example.com', 'FLEET_API_TOKEN': FLEET_TOKEN}
ALL_ENV = {**ENV, **SIMPLEMDM_ENV, **JAMF_ENV, **FLEET_ENV}
MDM_ENV_NAMES = ('SIMPLEMDM_API_KEY', 'JAMF_URL', 'JAMF_CLIENT_ID', 'JAMF_CLIENT_SECRET', 'FLEET_URL', 'FLEET_API_TOKEN')
SERIAL = 'C02ABC123DEF'
ARGS = {'serial': SERIAL, 'uuid': 'UUID1', 'agent_ids': 'agent-1', 'user': 'someone', 'date': '2026-01-01T00:00:00+0000'}
LATER = '2026-02-01T00:00:00+0000'
BASE = 'https://api.addigy.com/api/v2/o/org%2F1/devices'
OPTIONS = {'headers': {'x-api-key': TOKEN}, 'timeout': 30, 'allow_redirects': False}
TOKEN_URL = 'https://login.microsoftonline.com/tenant-1/oauth2/v2.0/token'
GRAPH_BASE = 'https://graph.microsoft.com/v1.0/deviceManagement/managedDevices'
GRAPH_HEADERS = {'Authorization': 'Bearer ' + GRAPH_TOKEN}
GRAPH_OPTIONS = {'timeout': 30, 'allow_redirects': False}
TOKEN_CALL = mock.call('POST', TOKEN_URL, data={'grant_type': 'client_credentials', 'client_id': 'client-1',
                                                 'client_secret': GRAPH_SECRET,
                                                 'scope': 'https://graph.microsoft.com/.default'}, **GRAPH_OPTIONS)
GRAPH_SEARCH_CALL = mock.call('GET', GRAPH_BASE, headers=GRAPH_HEADERS, params={
    '$filter': "serialNumber eq '%s'" % SERIAL, '$select': 'id,serialNumber,operatingSystem'}, **GRAPH_OPTIONS)
GRAPH_RETIRE_CALL = mock.call('POST', GRAPH_BASE + '/dev-1/retire', headers=GRAPH_HEADERS, params=None, **GRAPH_OPTIONS)

# SimpleMDM, Jamf and Fleet requests
SIMPLEMDM_BASE = 'https://a.simplemdm.com/api/v1/devices'
SIMPLEMDM_AUTH = (SIMPLEMDM_SECRET, '')
SIMPLEMDM_SEARCH_CALL = mock.call('GET', SIMPLEMDM_BASE, auth=SIMPLEMDM_AUTH, params={'search': SERIAL, 'limit': 100},
                                  timeout=30, allow_redirects=False)
SIMPLEMDM_UNENROLL_CALL = mock.call('POST', SIMPLEMDM_BASE + '/121/unenroll', auth=SIMPLEMDM_AUTH,
                                    timeout=30, allow_redirects=False)
JAMF_BASE = 'https://jamf.example.com'
JAMF_HEADERS = {'Authorization': 'Bearer ' + JAMF_TOKEN}
JAMF_TOKEN_CALL = mock.call('POST', JAMF_BASE + '/api/v1/oauth/token', data={
    'grant_type': 'client_credentials', 'client_id': 'jamf-client', 'client_secret': JAMF_SECRET},
    timeout=30, allow_redirects=False)
JAMF_SEARCH_CALL = mock.call('GET', JAMF_BASE + '/api/v4/computers-inventory', headers=JAMF_HEADERS, params=[
    ('section', 'GENERAL'), ('section', 'HARDWARE'), ('filter', 'hardware.serialNumber=="%s"' % SERIAL)],
    timeout=30, allow_redirects=False)
JAMF_UNENROLL_CALL = mock.call('POST', JAMF_BASE + '/api/v4/computers-inventory/1/remove-mdm-profile',
                               headers=JAMF_HEADERS, timeout=30, allow_redirects=False)
FLEET_BASE = 'https://fleet.example.com'
FLEET_HEADERS = {'Authorization': 'Bearer ' + FLEET_TOKEN}
FLEET_SEARCH_CALL = mock.call('GET', FLEET_BASE + '/api/v1/fleet/hosts', headers=FLEET_HEADERS,
                              params={'query': SERIAL, 'per_page': 100}, timeout=30, allow_redirects=False)
FLEET_UNENROLL_CALL = mock.call('DELETE', FLEET_BASE + '/api/v1/fleet/hosts/1/mdm', headers=FLEET_HEADERS,
                                timeout=30, allow_redirects=False)


def simplemdm_item(serial=SERIAL, device_id=121, mac=True):
    model, product = ('MacBook Pro', 'MacBookPro18,3') if mac else ('iPhone 15', 'iPhone15,2')
    return {'id': device_id, 'attributes': {'serial_number': serial, 'model_name': model, 'product_name': product}}


def simplemdm_page(items, more=False):
    return answer(200, body={'data': list(items), 'has_more': more})


def jamf_item(serial=SERIAL, device_id='1'):
    return {'id': device_id, 'hardware': {'serialNumber': serial}}


def jamf_page(items, more=False):
    return answer(200, body={'totalCount': len(items) + (1 if more else 0), 'results': list(items)})


def fleet_item(serial=SERIAL, device_id=1, platform='darwin'):
    return {'id': device_id, 'hardware_serial': serial, 'platform': platform}


def fleet_page(items, more=False):
    hosts = list(items)
    if more:
        # A full page of 100 hosts means Fleet may have more
        hosts += [fleet_item('ZZ%06d' % number, device_id=1000 + number) for number in range(100 - len(hosts))]
    return answer(200, body={'hosts': hosts})


def jamf_token(code=200, body=None):
    return answer(code, body=body if body is not None else {'access_token': JAMF_TOKEN})


# Per MDM: whether Jamf's token step applies, the expected requests, and the builders for a search page
MDM_CASES = {
    'SimpleMDM': {'token': False, 'search': SIMPLEMDM_SEARCH_CALL, 'unenroll': SIMPLEMDM_UNENROLL_CALL,
                  'item': simplemdm_item, 'page': simplemdm_page, 'ok': 202},
    'Jamf': {'token': True, 'search': JAMF_SEARCH_CALL, 'unenroll': JAMF_UNENROLL_CALL,
             'item': jamf_item, 'page': jamf_page, 'ok': 202},
    'Fleet': {'token': False, 'search': FLEET_SEARCH_CALL, 'unenroll': FLEET_UNENROLL_CALL,
              'item': fleet_item, 'page': fleet_page, 'ok': 204},
}


def mdm_calls(mdm, unenroll=True):
    """The mock.call list for one retire; Jamf fetches a token before each request."""
    case = MDM_CASES[mdm]
    calls = []
    for request in [case['search']] + ([case['unenroll']] if unenroll else []):
        if case['token']:
            calls.append(JAMF_TOKEN_CALL)
        calls.append(request)
    return calls


def mdm_replies(mdm, *replies, token=None):
    """Mock replies in the order the server makes the requests; Jamf asks for a token before each one."""
    if not MDM_CASES[mdm]['token']:
        return list(replies)
    token = jamf_token() if token is None else token
    steps = []
    for reply in replies:
        steps += [token, reply]
    return steps


def search_call(serial=SERIAL):
    body = {'query': {'filters': [{'audit_field': 'serial_number', 'operation': 'contains', 'value': serial}]},
            'desired_fact_identifiers': ['serial_number'], 'page': 1, 'per_page': 10}
    return mock.call('POST', BASE, json=body, **OPTIONS)


DELETE_CALL = mock.call('DELETE', BASE + '/' + SERIAL, json=None, **OPTIONS)


def device(serial=SERIAL, agent_id='agent-1'):
    return {'agentid': agent_id, 'orgid': 'org/1', 'facts': {'serial_number': {'type': 'string', 'value': serial}}}


def answer(code=200, *items, total=None, body=None):
    response = mock.Mock(status_code=code)
    response.json.return_value = body if body is not None else {
        'items': list(items), 'metadata': {'total': len(items) if total is None else total}}
    return response


def graph_device(serial=SERIAL, operating_system='macOS', device_id='dev-1'):
    return {'id': device_id, 'serialNumber': serial, 'operatingSystem': operating_system}


def graph_search(*items, next_link=False):
    body = {'value': list(items)}
    if next_link:
        body['@odata.nextLink'] = 'https://graph.microsoft.com/v1.0/next'
    return answer(200, body=body)


def graph_token(code=200, body=None):
    return answer(code, body=body if body is not None else {'access_token': GRAPH_TOKEN})


def load_api(directory, env=None):
    # The repo ships API_KEY empty and opens db.json in the cwd, so load a copy inside a temp directory
    with open(SOURCE, encoding='utf-8') as source:
        code = source.read()
    assert 'API_KEY = ""' in code
    path = os.path.join(directory, 'migration_api_under_test.py')
    with open(path, 'w', encoding='utf-8') as copy:
        copy.write(code.replace('API_KEY = ""', 'API_KEY = "%s"' % KEY))
    spec = importlib.util.spec_from_file_location('migration_api_under_test', path)
    module = importlib.util.module_from_spec(spec)
    previous = os.getcwd()
    os.chdir(directory)
    # Blank every setting first so the host environment cannot leak in
    settings = {name: '' for name in ADDIGY_NAMES + GRAPH_NAMES + MDM_ENV_NAMES}
    settings.update(ENV if env is None else env)
    try:
        with mock.patch.dict(os.environ, settings):
            spec.loader.exec_module(module)
    finally:
        os.chdir(previous)
    return module


class MigrationApiTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory()
        cls.module = load_api(cls.directory.name, ALL_ENV)

    @classmethod
    def tearDownClass(cls):
        cls.module.db.close()
        cls.directory.cleanup()

    def setUp(self):
        self.module.db.truncate()
        self.allowlist = os.path.join(self.directory.name, 'retire_serials.txt')
        with open(self.allowlist, 'w', encoding='utf-8') as file:
            file.write('# serials cleared for retire\n%s  # inline note\n' % SERIAL.lower())
        allowlist_patcher = mock.patch.object(self.module, 'ALLOWLIST_FILE', self.allowlist)
        allowlist_patcher.start()
        self.addCleanup(allowlist_patcher.stop)
        patcher = mock.patch.object(self.module.requests, 'request')
        self.addigy = patcher.start()
        self.addCleanup(patcher.stop)
        log_patcher = mock.patch.object(self.module.api, 'logger')
        self.log = log_patcher.start()
        self.addCleanup(log_patcher.stop)
        self.client = self.module.api.test_client()

    def call(self, endpoint, key=KEY, **changes):
        return self.client.get('/' + endpoint, query_string={**ARGS, **changes}, headers={'X-API-Key': key})

    def run_with(self, endpoint, *responses, **changes):
        self.addigy.reset_mock(return_value=True, side_effect=True)
        self.addigy.side_effect = list(responses)
        response = self.client.get('/' + endpoint, query_string={**ARGS, **changes}, headers={'X-API-Key': KEY})
        self.assertEqual(response.get_json(force=True), {'success': response.status_code == 200})
        return response.status_code

    def assert_refused(self, status, *responses, **changes):
        for endpoint in ('unenroll', 'delete'):
            with self.subTest(endpoint=endpoint):
                self.assertEqual(self.run_with(endpoint, *responses, **changes), status)
                self.assertNotIn('DELETE', [c.args[0] for c in self.addigy.call_args_list])
                self.assertEqual(self.module.db.all(), [])

    def record(self, **changes):
        return {'serial': SERIAL, 'uuid': 'UUID1', 'user': 'someone', 'agentID': 'agent-1',
                'unenrollTime': ARGS['date'], 'unenrolled': True, 'deleteTime': '', 'deleted': '', **changes}

    def test_wrong_key(self):
        for endpoint in ('unenroll', 'delete'):
            self.assertEqual(self.call(endpoint, key='wrong').status_code, 401)
        self.addigy.assert_not_called()

    def test_missing_settings_stop_the_server(self):
        for name in ENV:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as directory:
                with mock.patch.dict(ENV, {name: ''}), self.assertRaisesRegex(SystemExit, name):
                    load_api(directory)

    def test_unenroll_then_delete(self):
        self.assertEqual(self.run_with('unenroll', answer(200, device(SERIAL.lower())), answer(204)), 200)
        self.assertEqual(self.addigy.call_args_list, [search_call(), DELETE_CALL])
        self.assertEqual(self.module.db.all(), [self.record()])
        self.assertEqual(self.run_with('delete', answer()), 200)
        self.assertEqual(self.addigy.call_args_list, [search_call()])
        self.assertEqual(self.module.db.all(), [self.record(deleteTime=ARGS['date'], deleted=True)])

    def test_delete_removes_a_device_that_is_still_there(self):
        self.assertEqual(self.run_with('delete', answer(200, device()), answer(204)), 200)
        self.assertEqual(self.addigy.call_args_list, [search_call(), DELETE_CALL])
        self.assertEqual(self.module.db.all(), [self.record(unenrollTime='', deleteTime=ARGS['date'], deleted=True)])

    def test_invalid_values_never_reach_addigy(self):
        for name, value in (('serial', ''), ('serial', ' '), ('serial', 'C02ABC1'), ('serial', 'C02ABC123DEF456'),
                            ('serial', 'C02ABC1*'), ('serial', 'C02ABC1%'), ('serial', 'C02ABC12/..'),
                            ('serial', 'C02ABC123DEF\n'), ('agent_ids', ''), ('agent_ids', ' ')):
            with self.subTest(name=name, value=value):
                self.assert_refused(400, **{name: value})
                self.addigy.assert_not_called()

    def test_multiple_matches(self):
        self.assert_refused(409, answer(200, device(), device(SERIAL + 'X', 'agent-2')))

    def test_total_above_item_count(self):
        self.assert_refused(409, answer(200, device(), total=2))

    def test_single_match_with_longer_serial(self):
        self.assert_refused(409, answer(200, device(SERIAL + 'X')), serial=SERIAL)

    def test_agent_id_mismatch(self):
        self.assert_refused(409, answer(200, device(agent_id='agent-2')))

    def test_search_failures_are_not_no_devices(self):
        not_json = mock.Mock(status_code=200)
        not_json.json.side_effect = ValueError
        failures = [answer(code) for code in (302, 401, 403, 500)] + [not_json] + [answer(body=body) for body in (
            [], {}, {'items': []}, {'metadata': {'total': 0}}, {'items': None, 'metadata': {'total': 1}},
            {'items': [], 'metadata': {}}, {'items': [], 'metadata': {'total': '0'}},
            {'items': [], 'metadata': {'total': 1}}, {'items': [{}], 'metadata': {'total': 1}},
            {'items': [{'agentid': 'agent-1', 'facts': {}}], 'metadata': {'total': 1}})]
        for number, failure in enumerate(failures):
            with self.subTest(number=number):
                self.assert_refused(503, failure)

    def test_delete_failures(self):
        for endpoint in ('unenroll', 'delete'):
            for code in (302, 401, 500):
                with self.subTest(endpoint=endpoint, code=code):
                    self.assertEqual(self.run_with(endpoint, answer(200, device()), answer(code)), 503)
                    self.assertEqual(self.module.db.all(), [])

    def test_token_is_never_logged(self):
        error = self.module.requests.exceptions.InvalidHeader('bad header ' + TOKEN)
        self.assertEqual(self.run_with('delete', error), 503)
        self.run_with('delete', answer(401))
        self.assertNotIn(TOKEN, str(self.log.method_calls))

    def test_absent_device_on_unenroll(self):
        self.assertEqual(self.run_with('unenroll', answer()), 404)
        self.assertEqual(self.module.db.all(), [])
        self.module.db.insert(self.record())
        self.assertEqual(self.run_with('unenroll', answer()), 200)
        self.assertEqual(self.module.db.all(), [self.record()])
        self.assertEqual(self.run_with('unenroll', answer(), agent_ids='agent-2'), 404)

    def test_absent_device_on_delete(self):
        self.assertEqual(self.run_with('delete', answer()), 200)
        self.assertEqual(self.addigy.call_args_list, [search_call()])
        self.log.warning.assert_called_once()
        self.module.db.truncate()
        self.log.reset_mock()
        self.module.db.insert(self.record())
        self.assertEqual(self.run_with('delete', answer()), 200)
        self.log.warning.assert_not_called()
        self.assertIs(self.module.db.all()[0]['deleted'], True)
        self.module.db.truncate()
        self.assertEqual(self.run_with('delete', answer(body={'items': None, 'metadata': {'total': 0}})), 200)

    def test_already_deleted_shortcut_needs_the_same_agent_id(self):
        self.module.db.insert(self.record(deleted=True))
        self.assertEqual(self.run_with('delete'), 200)
        self.addigy.assert_not_called()
        self.assertEqual(self.run_with('delete', answer(200, device(agent_id='agent-2')), answer(204),
                                       agent_ids='agent-2'), 200)
        self.assertEqual(self.addigy.call_args_list, [search_call(), DELETE_CALL])
        self.assertEqual([r['agentID'] for r in self.module.db.all()], ['agent-2'])

    def test_re_migrated_mac_gets_a_fresh_record(self):
        self.module.db.insert(self.record(deleteTime='old', deleted=True))
        self.assertEqual(self.run_with('unenroll', answer(200, device()), answer(204)), 200)
        self.assertEqual(self.module.db.all(), [self.record()])

    def test_addigy_endpoints_answer_503_without_addigy_settings(self):
        with mock.patch.object(self.module, 'ADDIGY_CONFIGURED', False):
            for endpoint in ('unenroll', 'delete'):
                with self.subTest(endpoint=endpoint):
                    self.assertEqual(self.run_with(endpoint), 503)
        self.addigy.assert_not_called()
        self.assertEqual(self.module.db.all(), [])

    def test_delete_replaces_an_intune_record(self):
        self.module.db.insert(self.intune_record())
        self.assertEqual(self.run_with('delete', answer(200, device()), answer(204)), 200)
        self.assertEqual(self.module.db.all(), [self.record(unenrollTime='', deleteTime=ARGS['date'], deleted=True)])

    # Intune to Addigy

    def intune_record(self, **changes):
        return {'serial': SERIAL, 'uuid': 'UUID1', 'user': 'someone', 'agentID': '', 'unenrollTime': ARGS['date'],
                'unenrolled': True, 'deleteTime': '', 'deleted': '', 'oldMdm': 'Intune', **changes}

    def test_retire_and_finish_need_the_api_key(self):
        for endpoint in ('retire', 'finish'):
            with self.subTest(endpoint=endpoint):
                self.assertEqual(self.call(endpoint, key='wrong').status_code, 401)
                self.assertEqual(self.client.get('/' + endpoint, query_string=ARGS).status_code, 401)
        self.addigy.assert_not_called()

    def test_retire_refused_when_not_on_the_allowlist(self):
        self.assertEqual(self.run_with('retire', serial='C02ABC999XYZ'), 403)
        self.addigy.assert_not_called()
        self.assertEqual(self.module.db.all(), [])

    def test_retire_refused_when_the_allowlist_is_missing(self):
        with mock.patch.object(self.module, 'ALLOWLIST_FILE', os.path.join(self.directory.name, 'missing.txt')):
            self.assertEqual(self.run_with('retire'), 403)
        self.addigy.assert_not_called()
        self.assertEqual(self.module.db.all(), [])

    def test_retire_then_finish(self):
        self.assertEqual(self.run_with('retire', graph_token(), graph_search(graph_device()), graph_token(),
                                       answer(204)), 200)
        self.assertEqual(self.addigy.call_args_list, [TOKEN_CALL, GRAPH_SEARCH_CALL, TOKEN_CALL, GRAPH_RETIRE_CALL])
        self.assertEqual(self.module.db.all(), [self.intune_record()])
        self.assertEqual(self.run_with('finish', date=LATER), 200)
        self.addigy.assert_not_called()
        self.assertEqual(self.module.db.all(), [self.intune_record(deleteTime=LATER, deleted=True)])

    def test_retire_refuses_more_than_one_match(self):
        for responses in ((graph_search(graph_device(), graph_device(device_id='dev-2'))),
                          (graph_search(graph_device(), next_link=True))):
            with self.subTest(responses=responses):
                self.assertEqual(self.run_with('retire', graph_token(), responses), 409)
                self.assertEqual(self.addigy.call_args_list, [TOKEN_CALL, GRAPH_SEARCH_CALL])
                self.assertEqual(self.module.db.all(), [])

    def test_retire_refuses_a_device_that_is_not_macos(self):
        for device_row in (graph_device(operating_system='Windows'), graph_device(serial=SERIAL + 'X')):
            with self.subTest(device=device_row):
                self.assertEqual(self.run_with('retire', graph_token(), graph_search(device_row)), 409)
                self.assertEqual(self.addigy.call_args_list, [TOKEN_CALL, GRAPH_SEARCH_CALL])
                self.assertEqual(self.module.db.all(), [])

    def test_graph_failures_answer_503(self):
        failures = [
            (graph_token(401),),
            (graph_token(500),),
            (graph_token(body={}),),
            (requests.exceptions.ConnectionError('no route'),),
            (graph_token(), answer(500)),
            (graph_token(), graph_search(graph_device()), graph_token(), answer(403)),
            (graph_token(), graph_search(graph_device()), graph_token(), requests.exceptions.Timeout('slow')),
            (graph_token(), answer(200, body={'value': None})),
        ]
        for number, responses in enumerate(failures):
            with self.subTest(number=number):
                self.assertEqual(self.run_with('retire', *responses), 503)
                self.assertEqual(self.module.db.all(), [])

    def test_retire_not_found(self):
        self.assertEqual(self.run_with('retire', graph_token(), graph_search()), 404)
        self.assertEqual(self.addigy.call_args_list, [TOKEN_CALL, GRAPH_SEARCH_CALL])
        self.module.db.insert(self.record())
        self.assertEqual(self.run_with('retire', graph_token(), graph_search()), 404)
        self.assertEqual(self.module.db.all(), [self.record()])
        self.module.db.truncate()
        self.module.db.insert(self.intune_record(deleteTime=LATER, deleted=True))
        self.assertEqual(self.run_with('retire', graph_token(), graph_search()), 200)
        self.assertEqual(self.module.db.all(), [self.intune_record(deleteTime=LATER, deleted=True)])
        self.module.db.truncate()
        self.module.db.insert(self.intune_record())
        self.assertEqual(self.run_with('retire', graph_token(), graph_search()), 200)
        self.assertEqual(self.module.db.all(), [self.intune_record()])

    def test_repeat_retire_keeps_the_first_time(self):
        self.assertEqual(self.run_with('retire', graph_token(), graph_search(graph_device()), graph_token(),
                                       answer(204)), 200)
        self.assertEqual(self.run_with('retire', graph_token(), graph_search(graph_device()), graph_token(),
                                       answer(204), date=LATER), 200)
        self.assertEqual(self.module.db.all(), [self.intune_record()])
        self.assertEqual(self.run_with('retire', graph_token(), graph_search(), date=LATER), 200)
        self.assertEqual(self.module.db.all(), [self.intune_record()])

    def test_retire_after_finish_gets_a_fresh_record(self):
        self.module.db.insert(self.intune_record(deleteTime=LATER, deleted=True))
        self.assertEqual(self.run_with('retire', graph_token(), graph_search(graph_device()), graph_token(),
                                       answer(204), date=LATER), 200)
        self.assertEqual(self.module.db.all(), [self.intune_record(unenrollTime=LATER)])

    def test_finish_is_idempotent(self):
        self.assertEqual(self.run_with('finish'), 200)
        self.assertEqual(self.module.db.all(), [self.intune_record(unenrollTime='', deleteTime=ARGS['date'],
                                                                  deleted=True)])
        self.assertEqual(self.run_with('finish', date=LATER), 200)
        self.assertEqual(self.module.db.all(), [self.intune_record(unenrollTime='', deleteTime=ARGS['date'],
                                                                  deleted=True)])

    def test_finish_marks_an_unfinished_record_and_drops_addigy_records(self):
        self.module.db.insert(self.intune_record())
        self.assertEqual(self.run_with('finish', date=LATER), 200)
        self.assertEqual(self.module.db.all(), [self.intune_record(deleteTime=LATER, deleted=True)])
        self.module.db.truncate()
        self.module.db.insert(self.record())
        self.assertEqual(self.run_with('finish', date=LATER), 200)
        self.assertEqual(self.module.db.all(), [self.intune_record(unenrollTime='', deleteTime=LATER, deleted=True)])

    def test_intune_endpoints_reject_invalid_serial_or_blank_uuid(self):
        for name, value in (('serial', ''), ('serial', 'C02ABC1'), ('serial', 'C02ABC123DEF\n'), ('uuid', ' ')):
            for endpoint in ('retire', 'finish'):
                with self.subTest(endpoint=endpoint, name=name, value=value):
                    self.assertEqual(self.run_with(endpoint, **{name: value}), 400)
                    self.addigy.assert_not_called()

    def test_retire_accepts_a_blank_agent_id(self):
        self.assertEqual(self.run_with('retire', graph_token(), graph_search(), agent_ids=''), 404)

    def test_retire_answers_503_without_graph_settings(self):
        with mock.patch.object(self.module, 'GRAPH_CONFIGURED', False):
            self.assertEqual(self.run_with('retire'), 503)
        self.addigy.assert_not_called()

    def test_graph_secrets_never_reach_the_log(self):
        error = requests.exceptions.ConnectionError('secret ' + GRAPH_SECRET + ' token ' + GRAPH_TOKEN)
        self.assertEqual(self.run_with('retire', error), 503)
        self.assertEqual(self.run_with('retire', graph_token(401)), 503)
        self.assertEqual(self.run_with('retire', graph_token(), graph_search(graph_device()), graph_token(),
                                       answer(403)), 503)
        logged = str(self.log.method_calls)
        self.assertNotIn(GRAPH_SECRET, logged)
        self.assertNotIn(GRAPH_TOKEN, logged)

    def test_server_starts_with_either_complete_set(self):
        for env in (GRAPH_ENV, ADDIGY_ENV):
            with self.subTest(env=sorted(env)), tempfile.TemporaryDirectory() as directory:
                module = load_api(directory, env)
                self.assertEqual(module.ADDIGY_CONFIGURED, 'ADDIGY_API_TOKEN' in env)
                self.assertEqual(module.GRAPH_CONFIGURED, 'GRAPH_TENANT_ID' in env)
                module.db.close()

    def test_partial_graph_set_stops_the_server(self):
        for name in GRAPH_NAMES:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as directory:
                with self.assertRaisesRegex(SystemExit, name):
                    load_api(directory, {**ENV, name: ''})

    def test_no_complete_set_stops_the_server(self):
        with tempfile.TemporaryDirectory() as directory, self.assertRaisesRegex(SystemExit, 'ADDIGY_API_TOKEN'):
            load_api(directory, {})

    # SimpleMDM, Jamf and Fleet

    def retire_with(self, mdm, search, unenroll=None, token=None, **changes):
        replies = [search] if unenroll is None else [search, unenroll]
        return self.run_with('retire', *mdm_replies(mdm, *replies, token=token), mdm=mdm, **changes)

    def test_new_mdm_urls_lose_their_trailing_slash(self):
        self.assertEqual(self.module.JAMF_URL, 'https://jamf.example.com')
        self.assertEqual(self.module.FLEET_URL, 'https://fleet.example.com')

    def test_retire_success_from_each_new_mdm(self):
        for mdm, case in MDM_CASES.items():
            with self.subTest(mdm=mdm):
                self.module.db.truncate()
                self.assertEqual(self.retire_with(mdm, case['page']([case['item']()]),
                                                  unenroll=answer(case['ok']), new_mdm='Addigy'), 200)
                self.assertEqual(self.addigy.call_args_list, mdm_calls(mdm))
                self.assertEqual(self.module.db.all(), [self.intune_record(oldMdm=mdm, newMdm='Addigy')])

    def test_retire_not_found_from_each_new_mdm(self):
        for mdm, case in MDM_CASES.items():
            with self.subTest(mdm=mdm):
                self.module.db.truncate()
                self.assertEqual(self.retire_with(mdm, case['page']([])), 404)
                self.assertEqual(self.addigy.call_args_list, mdm_calls(mdm, unenroll=False))
                self.assertEqual(self.module.db.all(), [])
                self.module.db.insert(self.intune_record(oldMdm=mdm))
                self.assertEqual(self.retire_with(mdm, case['page']([])), 200)
                self.assertEqual(self.module.db.all(), [self.intune_record(oldMdm=mdm)])
                self.module.db.truncate()
                self.module.db.insert(self.intune_record(oldMdm='Intune'))
                self.assertEqual(self.retire_with(mdm, case['page']([])), 404)
                self.assertEqual(self.module.db.all(), [self.intune_record(oldMdm='Intune')])

    def test_retire_wrong_serial_from_each_new_mdm(self):
        # SimpleMDM and Fleet search by fuzzy match, so a longer serial is ignored; Jamf filters exactly
        for mdm, status in (('SimpleMDM', 404), ('Fleet', 404), ('Jamf', 409)):
            with self.subTest(mdm=mdm):
                self.module.db.truncate()
                case = MDM_CASES[mdm]
                self.assertEqual(self.retire_with(mdm, case['page']([case['item'](serial=SERIAL + 'X')])), status)
                self.assertEqual(self.addigy.call_args_list, mdm_calls(mdm, unenroll=False))
                self.assertEqual(self.module.db.all(), [])

    def test_retire_refuses_two_exact_matches_from_each_new_mdm(self):
        pairs = (('SimpleMDM', [simplemdm_item(device_id=121), simplemdm_item(device_id=122)]),
                 ('Jamf', [jamf_item(device_id='1'), jamf_item(device_id='2')]),
                 ('Fleet', [fleet_item(device_id=1), fleet_item(device_id=2)]))
        for mdm, items in pairs:
            with self.subTest(mdm=mdm):
                self.assertEqual(self.retire_with(mdm, MDM_CASES[mdm]['page'](items)), 409)
                self.assertEqual(self.addigy.call_args_list, mdm_calls(mdm, unenroll=False))
                self.assertEqual(self.module.db.all(), [])

    def test_retire_refuses_more_pages_from_each_new_mdm(self):
        for mdm, case in MDM_CASES.items():
            with self.subTest(mdm=mdm):
                self.assertEqual(self.retire_with(mdm, case['page']([case['item']()], more=True)), 409)
                self.assertEqual(self.addigy.call_args_list, mdm_calls(mdm, unenroll=False))
                self.assertEqual(self.module.db.all(), [])

    def test_retire_refuses_a_device_that_is_not_a_mac(self):
        for mdm, item in (('SimpleMDM', simplemdm_item(mac=False)), ('Fleet', fleet_item(platform='windows'))):
            with self.subTest(mdm=mdm):
                self.assertEqual(self.retire_with(mdm, MDM_CASES[mdm]['page']([item])), 409)
                self.assertEqual(self.addigy.call_args_list, mdm_calls(mdm, unenroll=False))
                self.assertEqual(self.module.db.all(), [])

    def test_new_mdm_api_failures_answer_503(self):
        for mdm, case in MDM_CASES.items():
            failures = [answer(401), answer(500), answer(302), requests.exceptions.ConnectionError('no route')]
            for number, failure in enumerate(failures):
                with self.subTest(mdm=mdm, stage='search', number=number):
                    self.assertEqual(self.retire_with(mdm, failure), 503)
                    self.assertEqual(self.addigy.call_args_list, mdm_calls(mdm, unenroll=False))
                    self.assertEqual(self.module.db.all(), [])
            for number, failure in enumerate(failures):
                with self.subTest(mdm=mdm, stage='unenroll', number=number):
                    self.assertEqual(self.retire_with(mdm, case['page']([case['item']()]), unenroll=failure), 503)
                    self.assertEqual(self.addigy.call_args_list, mdm_calls(mdm))
                    self.assertEqual(self.module.db.all(), [])

    def test_jamf_token_failures_answer_503(self):
        failures = [jamf_token(401), jamf_token(500), jamf_token(302), jamf_token(body={}),
                    jamf_token(body={'access_token': ''}), requests.exceptions.ConnectionError('no route')]
        for number, failure in enumerate(failures):
            with self.subTest(number=number):
                self.assertEqual(self.retire_with('Jamf', jamf_page([jamf_item()]), token=failure), 503)
                self.assertEqual(self.addigy.call_args_list, [JAMF_TOKEN_CALL])
                self.assertEqual(self.module.db.all(), [])

    def test_new_mdm_unexpected_bodies_answer_503(self):
        bodies = {
            'SimpleMDM': [{'data': [simplemdm_item(device_id='121')], 'has_more': False}, {'data': [simplemdm_item()]},
                          {'data': [], 'has_more': 'no'}, {'data': {}, 'has_more': False},
                          {'data': [{'id': 121}], 'has_more': False},
                          {'data': [{'id': 121, 'attributes': {'serial_number': 5}}], 'has_more': False}, []],
            'Jamf': [{'totalCount': 1, 'results': [jamf_item(device_id=1)]}, {'results': []},
                     {'totalCount': 0, 'results': [jamf_item()]}, {'totalCount': 1, 'results': [{'id': '1'}]},
                     {'totalCount': 1, 'results': {}}, {'totalCount': 1, 'results': [{'id': '1', 'hardware': {}}]}, []],
            'Fleet': [{'hosts': [fleet_item(device_id='1')]}, {}, {'hosts': {}},
                      {'hosts': [{'id': 1, 'hardware_serial': SERIAL}]}, {'hosts': ['1']}, []],
        }
        for mdm, bad_bodies in bodies.items():
            for number, body in enumerate(bad_bodies):
                with self.subTest(mdm=mdm, number=number):
                    self.assertEqual(self.retire_with(mdm, answer(200, body=body)), 503)
                    self.assertEqual(self.addigy.call_args_list, mdm_calls(mdm, unenroll=False))
                    self.assertEqual(self.module.db.all(), [])

    def test_new_mdms_answer_503_when_unconfigured(self):
        for mdm, flag in (('SimpleMDM', 'SIMPLEMDM_CONFIGURED'), ('Jamf', 'JAMF_CONFIGURED'),
                          ('Fleet', 'FLEET_CONFIGURED')):
            with self.subTest(mdm=mdm), mock.patch.object(self.module, flag, False):
                self.assertEqual(self.run_with('retire', mdm=mdm), 503)
                self.addigy.assert_not_called()
        self.assertEqual(self.module.db.all(), [])

    def test_new_mdms_refuse_serials_not_on_the_allowlist(self):
        for mdm in MDM_CASES:
            with self.subTest(mdm=mdm):
                self.assertEqual(self.run_with('retire', mdm=mdm, serial='C02ABC999XYZ'), 403)
                self.addigy.assert_not_called()
        self.assertEqual(self.module.db.all(), [])

    def test_new_mdm_secrets_never_reach_the_log(self):
        secrets = (SIMPLEMDM_SECRET, JAMF_SECRET, JAMF_TOKEN, FLEET_TOKEN)
        error = requests.exceptions.ConnectionError(' '.join(secrets))
        for mdm, case in MDM_CASES.items():
            self.assertEqual(self.retire_with(mdm, error), 503)
            self.assertEqual(self.retire_with(mdm, answer(401)), 503)
            self.assertEqual(self.retire_with(mdm, case['page']([case['item']()]), unenroll=error), 503)
        logged = str(self.log.method_calls)
        for secret in secrets:
            self.assertNotIn(secret, logged)

    def test_finish_marks_the_record_of_each_new_mdm(self):
        for mdm in MDM_CASES:
            with self.subTest(mdm=mdm):
                self.module.db.truncate()
                self.module.db.insert(self.intune_record(oldMdm=mdm))
                self.assertEqual(self.run_with('finish', mdm=mdm, date=LATER), 200)
                self.assertEqual(self.module.db.all(), [self.intune_record(oldMdm=mdm, deleteTime=LATER, deleted=True)])
        self.module.db.truncate()
        self.module.db.insert(self.intune_record(oldMdm='Jamf'))
        self.assertEqual(self.run_with('finish', mdm='Jamf', new_mdm='Addigy', date=LATER), 200)
        self.assertEqual(self.module.db.all(), [self.intune_record(oldMdm='Jamf', newMdm='Addigy',
                                                                  deleteTime=LATER, deleted=True)])
        self.addigy.assert_not_called()

    def test_retire_without_mdm_is_intune_and_stores_no_new_mdm_when_absent(self):
        self.assertEqual(self.run_with('retire', graph_token(), graph_search(graph_device()), graph_token(),
                                       answer(204)), 200)
        self.assertEqual(self.addigy.call_args_list, [TOKEN_CALL, GRAPH_SEARCH_CALL, TOKEN_CALL, GRAPH_RETIRE_CALL])
        self.assertEqual(self.module.db.all(), [self.intune_record()])
        self.assertNotIn('newMdm', self.module.db.all()[0])
        self.module.db.truncate()
        self.assertEqual(self.run_with('retire', graph_token(), graph_search(graph_device()), graph_token(),
                                       answer(204), new_mdm='Addigy'), 200)
        self.assertEqual(self.module.db.all(), [self.intune_record(newMdm='Addigy')])

    def test_unknown_or_repeated_mdm_is_refused_before_any_call(self):
        cases = ({'mdm': 'Addigy'}, {'mdm': 'Nope'}, {'new_mdm': 'Nope'}, {'mdm': 'Jamf', 'new_mdm': 'Jamf'},
                 {'mdm': 'Fleet', 'new_mdm': 'Fleet'}, {'new_mdm': 'Intune'})
        for endpoint in ('retire', 'finish'):
            for changes in cases:
                with self.subTest(endpoint=endpoint, changes=changes):
                    self.assertEqual(self.run_with(endpoint, **changes), 400)
                    self.addigy.assert_not_called()
                    self.assertEqual(self.module.db.all(), [])

    def test_unenroll_and_delete_store_new_mdm_without_old_mdm(self):
        self.assertEqual(self.run_with('unenroll', answer(200, device()), answer(204), new_mdm='Fleet'), 200)
        self.assertEqual(self.module.db.all(), [self.record(newMdm='Fleet')])
        self.assertNotIn('oldMdm', self.module.db.all()[0])
        self.module.db.truncate()
        self.assertEqual(self.run_with('delete', answer(200, device()), answer(204), new_mdm='Fleet'), 200)
        self.assertEqual(self.module.db.all(), [self.record(unenrollTime='', deleteTime=ARGS['date'], deleted=True,
                                                            newMdm='Fleet')])
        self.assertNotIn('oldMdm', self.module.db.all()[0])

    def test_unenroll_and_delete_refuse_bad_new_mdm(self):
        for endpoint in ('unenroll', 'delete'):
            for new_mdm in ('Nope', 'Addigy'):
                with self.subTest(endpoint=endpoint, new_mdm=new_mdm):
                    self.assertEqual(self.run_with(endpoint, new_mdm=new_mdm), 400)
                    self.addigy.assert_not_called()
                    self.assertEqual(self.module.db.all(), [])

    def test_delete_replaces_a_jamf_record(self):
        self.module.db.insert(self.intune_record(oldMdm='Jamf'))
        self.assertEqual(self.run_with('delete', answer(200, device()), answer(204)), 200)
        self.assertEqual(self.module.db.all(), [self.record(unenrollTime='', deleteTime=ARGS['date'], deleted=True)])

    def test_retire_with_jamf_needs_the_api_key(self):
        self.assertEqual(self.call('retire', key='wrong', mdm='Jamf').status_code, 401)
        self.assertEqual(self.client.get('/retire', query_string={**ARGS, 'mdm': 'Jamf'}).status_code, 401)
        self.addigy.assert_not_called()

    def test_server_starts_with_each_new_set_alone(self):
        for env in (SIMPLEMDM_ENV, JAMF_ENV, FLEET_ENV):
            with self.subTest(env=sorted(env)), tempfile.TemporaryDirectory() as directory:
                module = load_api(directory, env)
                self.assertEqual(module.SIMPLEMDM_CONFIGURED, 'SIMPLEMDM_API_KEY' in env)
                self.assertEqual(module.JAMF_CONFIGURED, 'JAMF_URL' in env)
                self.assertEqual(module.FLEET_CONFIGURED, 'FLEET_URL' in env)
                module.db.close()

    def test_partial_jamf_or_fleet_set_stops_the_server(self):
        for name in ('JAMF_URL', 'JAMF_CLIENT_ID', 'JAMF_CLIENT_SECRET', 'FLEET_URL', 'FLEET_API_TOKEN'):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as directory:
                with self.assertRaisesRegex(SystemExit, name):
                    load_api(directory, {**ALL_ENV, name: ''})

    def test_non_https_jamf_or_fleet_url_stops_the_server(self):
        for name, url in (('JAMF_URL', 'http://jamf.example.com'), ('FLEET_URL', 'http://fleet.example.com')):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as directory:
                with self.assertRaisesRegex(SystemExit, name + ' must start with https://'):
                    load_api(directory, {**ALL_ENV, name: url})


if __name__ == '__main__':
    unittest.main()
