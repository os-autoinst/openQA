function setupHostPreviousJobs() {
  const previousHostJobs = document.getElementById('previous_host_jobs');
  if (!previousHostJobs) return;
  const table = new DataTable('#previous_host_jobs', {
    ajax: previousHostJobs.dataset.ajaxUrl,
    deferRender: true,
    columns: [{data: 'name'}, {data: 'worker'}, {data: 'result_stats'}, {data: 'finished'}],
    processing: true,
    serverSide: true,
    order: [[3, 'desc']],
    columnDefs: [
      {
        targets: 0,
        className: 'test',
        render: renderTestName
      },
      {
        targets: 1,
        render: data => (data ? ':' + data : '')
      },
      {targets: 2, render: renderTestResult},
      {targets: 3, render: renderTimeAgo}
    ]
  });
  table.on('draw.dt', setupTestButtons);
  const filter = document.getElementById('previous_host_jobs_filter');
  if (filter) filter.style.display = 'none';
}

function setupWorkerNeedles() {
  const previousJobsEl = document.getElementById('previous_jobs');
  if (!previousJobsEl) return;
  const table = new DataTable('#previous_jobs', {
    ajax: previousJobsEl.dataset.ajaxUrl,
    deferRender: true,
    columns: [{data: 'name'}, {data: 'result_stats'}, {data: 'finished'}],
    processing: true,
    serverSide: true,
    order: [[2, 'desc']],
    columnDefs: [
      {
        targets: 0,
        className: 'test',
        render: renderTestName
      },
      {targets: 1, render: renderTestResult},
      {targets: 2, render: renderTimeAgo}
    ]
  });
  table.on('draw.dt', setupTestButtons);
  const filter = document.getElementById('previous_jobs_filter');
  if (filter) filter.style.display = 'none';
}

// a reserved worker running a job is labelled "Working (Reserved)" and matches both filters on purpose
const WORKER_STATUS_FILTERS = ['Idle', 'Offline', 'Working', 'Unavailable', 'Reserved'];
const DEFAULT_WORKER_STATUS_FILTER = 'Idle';

function filterWorkerStatus(column, status) {
  column.search(status ? '\\b' + status + '\\b' : '', true, false).draw();
}

function loadWorkerTable() {
  const table = new DataTable('#workers', {
    initComplete: function () {
      this.api()
        .columns()
        .every(function () {
          const column = this;
          const colheader = this.header();
          if (colheader.textContent.trim() !== 'Status') return;
          const select = document.createElement('select');
          select.id = 'workers_online';
          const allOption = document.createElement('option');
          allOption.value = '';
          allOption.textContent = 'All';
          select.appendChild(allOption);
          WORKER_STATUS_FILTERS.forEach(status => {
            const option = document.createElement('option');
            option.value = status;
            option.textContent = status;
            select.appendChild(option);
          });
          select.addEventListener('change', function () {
            filterWorkerStatus(column, this.value);
          });
          select.value = DEFAULT_WORKER_STATUS_FILTER;
          colheader.replaceChildren(select);
          filterWorkerStatus(column, DEFAULT_WORKER_STATUS_FILTER);
        });
    }
  });

  // prevent sorting when worker status selection clicked
  document.addEventListener('click', function (event) {
    if (event.target.id === 'workers_online') {
      event.stopPropagation();
    }
  });

  setupTablePersistence(table, {
    customFilters: {
      status: {column: 4, element: '#workers_online', defaultValue: 'Idle'}
    }
  });
}

function requestWorkerChange(url, options, failureMessage, onSuccess, onError = null) {
  fetchWithCSRF(url, options)
    .then(response => response.json())
    .then(response => {
      if (response.error) throw response.error;
      onSuccess(response);
    })
    .catch(error => {
      if (onError) onError(error);
      else addFlash('danger', failureMessage + error);
    });
}

function reservationUrl(workerId) {
  return '/api/v1/workers/' + workerId + '/reservation';
}

function openReserveModal(reserveBtn) {
  const duration = document.getElementById('reserveWorkerDuration');
  duration.value = duration.dataset.defaultDuration;
  document.getElementById('reserveWorkerId').value = reserveBtn.dataset.workerId;
  document.getElementById('reserveWorkerName').value = reserveBtn.dataset.workerName;
  document.getElementById('reserveWorkerComment').value = '';
  document.getElementById('reserveWorkerClass').value = '';
  document.getElementById('reserveModalFlash').replaceChildren();
  const force = document.getElementById('reserveWorkerForce');
  if (force) force.checked = false;

  const host = reserveBtn.dataset.workerHost;
  const scopeContainer = document.getElementById('reserveScopeContainer');
  const reserveHostInput = document.getElementById('reserveHostName');
  if (host) {
    document.getElementById('reserveScopeHostName').textContent = host;
    reserveHostInput.value = host;
    document.getElementById('reserveScopeInstance').checked = true;
    scopeContainer.style.display = 'block';
  } else {
    scopeContainer.style.display = 'none';
    reserveHostInput.value = '';
  }

  new bootstrap.Modal(document.getElementById('reserveWorkerModal')).show();
}

function openHostReserveModal(host, count) {
  const duration = document.getElementById('reserveWorkerDuration');
  duration.value = duration.dataset.defaultDuration;
  document.getElementById('reserveWorkerId').value = '';
  document.getElementById('reserveWorkerName').value = 'All ' + count + ' instances on ' + host;
  document.getElementById('reserveWorkerComment').value = '';
  document.getElementById('reserveWorkerClass').value = '';
  document.getElementById('reserveModalFlash').replaceChildren();
  const force = document.getElementById('reserveWorkerForce');
  if (force) force.checked = false;

  document.getElementById('reserveScopeContainer').style.display = 'none';
  document.getElementById('reserveHostName').value = host;
  document.getElementById('reserveScopeHost').checked = true;

  new bootstrap.Modal(document.getElementById('reserveWorkerModal')).show();
}

function submitReserve(event) {
  event.preventDefault();
  const force = document.getElementById('reserveWorkerForce');
  const body = new URLSearchParams({
    comment: document.getElementById('reserveWorkerComment').value,
    duration: document.getElementById('reserveWorkerDuration').value,
    worker_class: document.getElementById('reserveWorkerClass').value,
    force: force && force.checked ? 1 : 0
  });
  const options = {method: 'POST', headers: {'Content-Type': 'application/x-www-form-urlencoded'}, body};

  document.getElementById('reserveModalFlash').replaceChildren();

  const isHostScope = document.getElementById('reserveScopeHost').checked;
  const hostName = document.getElementById('reserveHostName').value;
  const url =
    isHostScope && hostName
      ? '/api/v1/worker_hosts/' + hostName + '/reservation'
      : reservationUrl(document.getElementById('reserveWorkerId').value);

  requestWorkerChange(
    url,
    options,
    "The reservation couldn't be performed: ",
    () => window.location.reload(),
    error =>
      addFlash(
        'danger',
        "The reservation couldn't be performed: " + error,
        document.getElementById('reserveModalFlash')
      )
  );
}

function releaseWorker(releaseBtn) {
  requestWorkerChange(
    reservationUrl(releaseBtn.dataset.workerId),
    {method: 'DELETE'},
    "The worker reservation couldn't be released: ",
    () => window.location.reload()
  );
}

function releaseHost(host) {
  requestWorkerChange(
    '/api/v1/worker_hosts/' + host + '/reservation',
    {method: 'DELETE'},
    "The worker host reservation couldn't be released: ",
    () => window.location.reload()
  );
}

function deleteWorker(deleteBtn) {
  requestWorkerChange(
    deleteBtn.getAttribute('post_delete_url'),
    {method: 'DELETE'},
    "The worker couldn't be deleted: ",
    response => {
      const table = new DataTable('#workers');
      const tr = deleteBtn.closest('tr');
      if (tr) table.row(tr).remove().draw();
      addFlash('info', response.message);
    }
  );
}
