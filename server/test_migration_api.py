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
    settings = {name: '' for name in ADDIGY_NAMES + GRAPH_NAMES}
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
        cls.module = load_api(cls.directory.name)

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


if __name__ == '__main__':
    unittest.main()
