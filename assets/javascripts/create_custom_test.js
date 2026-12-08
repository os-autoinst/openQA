function setupCreateCustomTestForm() {
  const form = document.getElementById('create-custom-test-form');
  const editor = (window.customTestCodeEditor = setupAceEditor('create-custom-test-code', 'ace/mode/perl'));
  editor.setOptions({minLines: 10});
  form.elements.language.addEventListener('change', event => setCustomTestEditorMode(event.target.value));
  form.addEventListener('submit', event => {
    event.preventDefault();
    createCustomTest(form, false);
  });
  document
    .getElementById('create-custom-test-preview-button')
    .addEventListener('click', () => createCustomTest(form, true));
  document.getElementById('create-custom-test-code-file').addEventListener('change', event => {
    const file = event.target.files[0];
    if (file) {
      file.text().then(text => {
        editor.setValue(text, -1);
        const language = {py: 'python', lua: 'lua'}[file.name.split('.').pop()] ?? 'perl';
        form.elements.language.value = language;
        setCustomTestEditorMode(language);
      });
    }
  });
}

function setCustomTestEditorMode(language) {
  const mode = {python: 'ace/mode/python', lua: 'ace/mode/lua'}[language] ?? 'ace/mode/perl';
  window.customTestCodeEditor.session.setMode(mode);
}

function customTestJobId(value) {
  const match = value.trim().match(/^(\d+)$|\/tests\/(\d+)(?:\D|$)/);
  return match ? (match[1] ?? match[2]) : undefined;
}

function customTestParams(form, dryRun) {
  const params = getNonEmptyFormParams(form);
  params.delete('job');
  params.set('schedule', form.elements.schedule.value);
  const lines = document
    .getElementById('create-custom-test-settings')
    .value.split('\n')
    .filter(line => line.trim().length > 0);
  for (const line of lines) {
    const [key, ...value] = line.split('=');
    if (value.length === 0 || !/^[A-Z0-9_]+$/.test(key.trim())) {
      throw `Invalid setting "${line}", specify KEY=value with an upper-case KEY.`;
    }
    params.set(key.trim(), value.join('=').trim());
  }
  const code = window.customTestCodeEditor.getValue();
  if (code.trim().length > 0 && code !== window.customTestGenericCode) {
    params.set('code', code);
  }
  if (dryRun) {
    params.set('dry_run', 1);
  }
  return params;
}

function showCustomTestPreview(json) {
  if (window.customTestCodeEditor.getValue().trim().length === 0 && json.code) {
    window.customTestCodeEditor.setValue(json.code, -1);
    window.customTestGenericCode = json.code;
    setCustomTestEditorMode(json.language);
    document.getElementById('create-custom-test-language').value = json.language;
  }
  const settings = Object.keys(json.settings)
    .sort()
    .map(key => `${key}=${json.settings[key]}`);
  const missing = json.missing_assets.length > 0 ? `\n\nMissing assets: ${json.missing_assets.join(', ')}` : '';
  const preview = document.getElementById('create-custom-test-preview');
  preview.textContent = `Settings of the job to be created:\n${settings.join('\n')}${missing}`;
  preview.classList.remove('d-none');
}

function addTextFlash(status, text) {
  const span = document.createElement('span');
  span.textContent = text;
  addFlash(status, span);
}

function createCustomTest(form, dryRun) {
  let body;
  try {
    body = customTestParams(form, dryRun);
  } catch (error) {
    addTextFlash('danger', error);
    return;
  }
  const jobId = customTestJobId(form.elements.job.value);
  if (form.elements.job.value.trim().length > 0 && jobId === undefined) {
    addTextFlash('danger', 'Specify the ID or URL of the base job.');
    return;
  }
  if (jobId !== undefined) {
    body.set('job', jobId);
  }
  fetchWithCSRF(form.dataset.apiUrl, {method: 'POST', body})
    .then(handleJSONResponseOrThrow)
    .then(({response, json}) => {
      if (!response.ok) {
        throw json.error ?? `Server returned ${response.status}: ${response.statusText}`;
      }
      if (dryRun) {
        showCustomTestPreview(json);
        return;
      }
      const url = `${form.dataset.jobUrl}/${json.id}`;
      addFlash('info', `Custom test job <a href="${url}">${json.id}</a> has been created.`);
    })
    .catch(error => addTextFlash('danger', `Unable to create custom test job: ${error}`));
}
