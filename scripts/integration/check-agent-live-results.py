#!/usr/bin/env python3
"""Fail closed on an opt-in suite skipped or only partly selected by a runner."""
import json
import re
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

ANDROID_CASES = {'tmuxReconnect', 'tmuxRC', 'list', 'signAndVerify', 'onwardSSH', 'gitOverSSH', 'notAllowed',
                 'forwardingOff', 'fifthConnection', 'hostileUInt32', 'hostileOverCap',
                 'byteAtATime', 'incompleteDeadline', 'garbageAfterRequest',
                 'declinedThenApproved', 'hostRevocation', 'keyRevocation', 'heldApprovalKeepsOtherChannelTraffic'}
ANDROID_EVIDENCE_CASES = {'assertionsAndTeardownMustFinishBeforeMarkerCommit', 'failingPromptAssertionNeverCommitsProposedMarker'}
IOS_CASES = {'test_liveAgent' + name for name in (
    'TmuxReconnect', 'TmuxRC', 'List', 'SignAndVerify', 'OnwardSSH', 'GitOverSSH', 'NotAllowed', 'ForwardingOff',
    'FifthConnection', 'HostileUInt32', 'HostileOverCap', 'ByteAtATime', 'IncompleteDeadline',
    'GarbageAfterRequest', 'DeclinedThenApproved', 'HostRevocation', 'KeyRevocation')}
MARKERS = {'TMUX_RECONNECT', 'TMUX_RC', 'LIST', 'SIGN', 'SSH', 'NOT_ALLOWED', 'OFF', 'FIFTH', 'HOSTILE_UINT32',
           'HOSTILE_OVER_CAP', 'HOSTILE_SPLIT', 'HOSTILE_INCOMPLETE', 'HOSTILE_GARBAGE',
           'DECLINED', 'HOST_REVOKED', 'KEY_REVOKED'}


def objects(value):
    if isinstance(value, dict):
        yield value
        for item in value.values():
            yield from objects(item)
    elif isinstance(value, list):
        for item in value:
            yield from objects(item)


def check_android(location):
    reports = [ET.parse(path).getroot() for path in Path(location).rglob('TEST-*.xml')]
    for report in reports:
        for suite in report.iter('testsuite'):
            assert int(suite.get('failures', '0')) == 0 and int(suite.get('errors', '0')) == 0, 'test suite recorded a failure'
    cases = [case for report in reports for case in report.iter('testcase')
             if case.get('classname', '').endswith('.SSHAgentLiveInstrumentedTest')]
    assert len(cases) == len(ANDROID_CASES), f'expected {len(ANDROID_CASES)} live agent cases, found {len(cases)}'
    assert {case.get('name') for case in cases} == ANDROID_CASES
    evidence = [case for report in reports for case in report.iter('testcase')
                if case.get('classname', '').endswith('.SSHAgentLiveEvidenceTest')]
    assert len(evidence) == len(ANDROID_EVIDENCE_CASES) and {case.get('name') for case in evidence} == ANDROID_EVIDENCE_CASES, 'evidence regressions did not run'
    cases += evidence
    assert all(not list(case.iter('skipped')) and not list(case.iter('failure'))
               and not list(case.iter('error')) for case in cases), 'agent cases must pass without skips'


def check_ios(location, selected):
    nodes = list(objects(json.loads(Path(location).read_text())))
    assert not any(str(node.get('result', '')).lower() in ('failed', 'failure', 'error', 'timed out', 'aborted', 'interrupted')
                   for node in nodes), 'test run recorded a failure'
    cases = [node for node in nodes if node.get('nodeType') == 'Test Case']
    expected = IOS_CASES if selected.endswith('RealHostAgentForwardingIntegrationTests') else {selected.split('/')[-1]}
    names = {node['name'].removesuffix('()') for node in cases}
    assert len(cases) == len(expected) and names == expected, (expected, names)
    assert all(node['result'] == 'Passed' for node in cases), 'agent cases must pass without XCTest skips'


def check_markers(log, platform):
    required = {'TESSERA_AGENT_FWD_' + marker + '_OK' for marker in MARKERS}
    if platform == 'android':
        required.add('TESSERA_AGENT_FWD_HELD_TRAFFIC_OK')
    git = {'TESSERA_AGENT_FWD_GIT_OK', 'TESSERA_AGENT_FWD_GIT_SKIP'}
    summaries = re.findall(r'TESSERA_AGENT_FWD_SUMMARY platform=' + re.escape(platform) + r' markers=([A-Z0-9_,]*)', log)
    assert len(summaries) == 1, 'expected exactly one platform summary'
    summary = summaries[0].split(',')
    assert len(summary) == len(set(summary)), 'duplicate summary marker'
    assert set(summary) - git == required and len(set(summary) & git) == 1, 'summary omitted a passing case'
    printed = set()
    for line in log.splitlines():
        if 'TESSERA_AGENT_FWD_SUMMARY' not in line:
            printed.update(set(re.findall(r'\bTESSERA_AGENT_FWD_[A-Z0-9_]+\b', line)) & (required | git))
    assert printed == set(summary), 'case markers and summary disagree'


def main():
    platform, location = sys.argv[1:3]
    if platform == 'android':
        check_android(location)
    elif platform == 'ios':
        check_ios(location, sys.argv[3])
    elif platform == 'markers':
        # A log alone cannot prove success: a failing assertion can quote any
        # remote output. Require the actual run result as well as its summary.
        assert len(sys.argv) >= 5, 'marker verification requires platform and result file/directory'
        target, results = sys.argv[3:5]
        if target == 'android':
            check_android(results)
        elif target == 'ios':
            check_ios(results, 'TesseraTests/RealHostAgentForwardingIntegrationTests')
        else:
            raise AssertionError(target)
        check_markers(Path(location).read_text(), target)
    else:
        raise AssertionError(platform)
    print(f'TESSERA_AGENT_FWD_EVIDENCE_OK platform={platform}')


if __name__ == '__main__':
    main()
