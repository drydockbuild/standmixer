"""Exercise the shipped event filter using synthetic events only."""
import json
from pathlib import Path
import select
import subprocess
import sys
import tempfile

helper = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else (
    Path(__file__).resolve().parents[1] / 'Plugins/codex-standmixer/bin/StandMixerHelper'
)
command = [str(helper), '--standmixer', 'worker-display']


def line(**event):
    return json.dumps(event) + '\n'


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    counts = line(type='item.started', item={'type':'command_execution','command':'echo private'}) * 25
    changes = line(type='item.completed', item={'type':'file_change','changes':[{'path':'test/file.swift'}]})
    complete = line(type='turn.completed', usage={'input_tokens':124,'output_tokens':15})
    message = line(type='item.completed', item={'type':'agent_message','text':'Live note'})
    log = root / 'events.jsonl'
    with subprocess.Popen(command + ['codex', log], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True) as job:
        job.stdin.write(message)
        job.stdin.flush()
        assert select.select([job.stdout], [], [], 4)[0], 'No live output before EOF'
        assert job.stdout.readline().strip() == 'Live note'
        assert job.poll() is None
        visible, _ = job.communicate(counts + changes + complete, timeout=5)
        assert job.returncode == 0 and '25 commands' in visible and 'file.swift' in visible
        assert 'echo private' not in visible and '124 input tokens' in visible
    assert log.read_text() == message + counts + changes + complete
    assert log.stat().st_mode & 0o777 == 0o600
    result = subprocess.run(command + ['codex', log], input=complete, capture_output=True, text=True)
    assert result.returncode and log.read_text().startswith(message)
    full = subprocess.run(command + ['codex', root/'verbose', '--full'], input=counts + complete,
                          text=True, capture_output=True, check=True)
    assert full.stdout.count('echo private') == 25
    for index, data in enumerate([message, 'bad\n'+complete, line(type='turn.failed', error={'message':'failed'})]):
        assert subprocess.run(command + ['codex', root/f'failure-{index}'], input=data, text=True,
                              capture_output=True).returncode
    with subprocess.Popen(command + ['codex', root/'cancel'], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True) as job:
        job.stdin.write(message)
        job.stdin.flush()
        assert select.select([job.stdout], [], [], 4)[0]
        job.terminate()
        assert job.wait(timeout=5) != 0
    output = root/'result.json'
    events = line(type='assistant', message={'content':[
        {'type':'text','text':'Progress'},
        {'type':'tool_use','name':'Edit','input':{'file_path':'src/example.swift'}},
        {'type':'tool_use','name':'Bash','input':{'command':'echo hidden'}},
        {'type':'thinking','thinking':'internal'}]})
    events += line(type='user', message={'content':[{'type':'text','text':'private prompt'}]})
    final = line(type='result', subtype='success', is_error=False, result='Done')
    claude = subprocess.run(command + ['claude', root/'stream', output], input=events + final,
                            capture_output=True, text=True, check=True)
    assert claude.stdout.splitlines() == ['Progress','✎ Editing example.swift','Done']
    assert output.read_text() == final and (root/'stream').read_text() == events + final
    failed = subprocess.run(command + ['claude', root/'failed', root/'error.json'],
                            input=line(type='result',subtype='error',is_error=True,result='Run failed'),
                            capture_output=True,text=True)
    assert failed.returncode and 'Run failed' in failed.stdout
    print('Passed live progress, quiet/full commands, private files, failures, cancellation and Claude results.')
