/* jshint esversion: 6 */

const filters = ['todo', 'relevant'];
let is_operator;
let is_admin;
let immediate_job_priority;
let restart_url;
let cancel_url;

function addClassToArray(data, theclass) {
  for (let i = 0; i < data.length; ++i) {
    const el = document.getElementById('job_' + data[i]);
    if (el) el.classList.add(theclass);
  }
}

function removeClassFromArray(data, theclass) {
  for (let i = 0; i < data.length; ++i) {
    const el = document.getElementById('job_' + data[i]);
    if (el) el.classList.remove(theclass);
  }
}

function highlightJobs() {
  const children = JSON.parse(this.dataset.children || '[]');
  const parents = JSON.parse(this.dataset.parents || '[]');
  addClassToArray(children, 'highlight_child');
  addClassToArray(parents, 'highlight_parent');
}

function unhighlightJobs() {
  if (document.activeElement == this) {
    return;
  }
  const children = JSON.parse(this.dataset.children || '[]');
  const parents = JSON.parse(this.dataset.parents || '[]');
  removeClassFromArray(children, 'highlight_child');
  removeClassFromArray(parents, 'highlight_parent');
}

function highlightJobsHtml(children, parents) {
  return (
    ' data-children="[' + children.toString() + ']" data-parents="[' + parents.toString() + ']" class="parent_child"'
  );
}

function renderMediumName(data, type, row) {
  let link = urlWithBase(
    '/tests/overview?build=' +
      encodeURIComponent(row.build) +
      '&distri=' +
      encodeURIComponent(row.distri) +
      '&version=' +
      encodeURIComponent(row.version)
  );
  if (row.group) {
    link += '&groupid=' + encodeURIComponent(row.group);
  }

  let name = "<a href='" + htmlEscape(link) + "'>" + 'Build' + htmlEscape(row.build) + '</a>';
  name += ' of ';
  return name + htmlEscape(row.distri + '-' + row.version + '-' + row.flavor + '.' + row.arch);
}

function renderTestName(data, type, row) {
  if (type !== 'display') {
    return data;
  }

  let html = '';
  if (is_operator) {
    html += '<a class="copy-jobid" href="#" data-jobid="' + row.id + '">';
    html += '<i class="action fa-solid fa-fw fa-copy" title="Copy job id"></i></a>';
    if (row.result !== 'none') {
      // allow to restart finished jobs
      if (!row.clone) {
        const url = restart_url.replace('REPLACEIT', row.id);
        html += ' <a class="restart" href="' + htmlEscape(url) + '">';
        html += '<i class="action fa-solid fa-fw fa-rotate-left" title="Restart job"></i></a>';
      } else {
        html += '<i class="fa-solid fa-fw"></i>';
      }
    } else {
      // allow to cancel scheduled and running jobs
      const url = cancel_url.replace('REPLACEIT', row.id);
      html += ' <a class="cancel" href="' + url + '">';
      html += '<i class="action fa-solid fa-fw fa-circle-xmark" title="Cancel job"></i></a>';
    }
  }
  html += '<a href="' + urlWithBase('/tests/' + row.id) + '">';
  if (row.result !== 'none') {
    html += '<i class="status fa-solid fa-circle result_' + row.result + '" title="Done: ' + row.result + '"></i>';
  } else if (row.state === 'scheduled') {
    let title = 'Scheduled';
    if (row.reason) {
      title += ': ' + row.reason;
    }
    if (typeof row.blocked_by_id === 'number') {
      html += '<i class="status fa-solid fa-circle state_blocked" title="Blocked"></i>';
    } else {
      html += '<i class="status fa-solid fa-circle state_scheduled" title="' + htmlEscape(title) + '"></i>';
    }
  } else if (row.state === 'assigned') {
    html += '<i class="status fa-solid fa-circle state_running" title="Assigned"></i>';
  } else {
    html += '<i class="status fa-solid fa-circle state_running" title="Running"></i>';
  }
  html += '</a> ';
  html += '<a href="' + urlWithBase('/tests/' + row.id) + '" class="name">' + htmlEscape(data) + '</a>';

  const deps = row.deps;
  if (deps) {
    const dependencyResult = showJobDependency(deps);
    let dependencyHtml = '';
    if (dependencyResult.title !== undefined) {
      dependencyHtml =
        ' <a href="' +
        urlWithBase('/tests/' + row.id) +
        '" title="' +
        dependencyResult.title +
        '"' +
        highlightJobsHtml(dependencyResult['data-children'], dependencyResult['data-parents']) +
        '><i class="fa-solid fa-code-fork"></i></a>';
    }
    html += dependencyHtml;
  }
  if (row.comment_data) {
    html += renderComments(row);
  }
  html += renderRestarts(row);

  return html;
}

function renderTimeAgo(data, type, row, position, notAvailableMessage) {
  const haveData = data && data !== 'Z';
  if (type === 'display') {
    return haveData
      ? '<span title="' + data + '">' + timeago.format(data) + '</span>'
      : notAvailableMessage
        ? notAvailableMessage
        : 'not yet';
  }
  return haveData ? data : 'Z-9999-12-31';
}

function renderTimeAgoForFinished(data, type, row, position) {
  return renderTimeAgo(data, type, row, position, 'never started');
}

function renderProgress(data, type, row) {
  const progress = data && data.modcount > 0 ? Math.round((data.moddone / data.modcount) * 100) : undefined;
  if (type !== 'display') {
    return progress ? progress : 0;
  }
  const state = row ? row.state : '';
  const progressText = progress === undefined ? state : progress + ' %';
  const progressClass = progress === undefined ? 'progress-bar progress-bar-striped active' : 'progress-bar';
  const progressWidth = progress === undefined ? 100 : progress;
  const progressBar =
    '<div class="' +
    progressClass +
    '" role="progressbar" style="width: ' +
    progressWidth +
    '%; min-width: 2em;" aria-valuemax="100" aria-valuemin="0" aria-valuenow="' +
    progress +
    '">' +
    progressText +
    '</div>';
  return '<div class="progress">' + progressBar + '</div>';
}

function renderPriority(data, type, row) {
  if (type !== 'display') {
    return data;
  }
  let text = ' <span class="prio-value">' + data + '</span> ';
  if (row.prio_explanation) {
    text =
      ' <span class="prio-value" data-bs-toggle="tooltip" title="' + row.prio_explanation + '">' + data + '</span> ';
  }
  if (!is_operator) {
    return text;
  }
  const jobId = row.id;
  const prioritizeNowLink =
    is_admin && immediate_job_priority !== undefined
      ? '<a class="prio-now" data-method="post" href="javascript:void(0);" ' +
        'title="Schedule job immediately with higher priority" onclick="prioritizeJobNow(' +
        jobId +
        ', this); return false;"><i class="fa-solid fa-bolt"></i></a> '
      : '';
  const decreasePrioLink =
    '<a class="prio-down" data-method="post" href="javascript:void(0);" onclick="decreaseJobPrio(' +
    jobId +
    ', this); return false;"><i class="fa-regular fa-square-minus"></i></a>';
  const increasePrioLink =
    '<a class="prio-up" data-method="post" href="javascript:void(0);" onclick="increaseJobPrio(' +
    jobId +
    ', this); return false;"><i class="fa-regular fa-square-plus"></i></a>';
  return prioritizeNowLink + decreasePrioLink + text + increasePrioLink;
}

// define functions to increase/decrease/set a job priority and update the UI accordingly
// note: These functions are also used by the info panel on the test details page.
function increaseJobPrio(jobId, linkElement) {
  changeJobPrio(jobId, 10, linkElement);
}

function decreaseJobPrio(jobId, linkElement) {
  changeJobPrio(jobId, -10, linkElement);
}

function getPrioValueElement(linkElement) {
  return linkElement?.parentElement?.querySelector('.prio-value');
}

function prioritizeJobNow(jobId, linkElement, targetPrio = immediate_job_priority) {
  if (targetPrio === undefined) {
    addFlash('danger', 'Unable to set priority: immediate job priority is not configured.');
    return;
  }
  const prioValueElement = getPrioValueElement(linkElement);
  const currentPrio = parseInt(prioValueElement?.textContent, 10);
  if (!Number.isNaN(currentPrio) && currentPrio <= targetPrio) {
    addFlash('info', `Job ${jobId} already has equal or higher priority (${currentPrio}).`);
    return;
  }
  setJobPrio(jobId, targetPrio, linkElement, prioValueElement);
}

function changeJobPrio(jobId, delta, linkElement) {
  const prioValueElement = getPrioValueElement(linkElement);
  const currentPrio = parseInt(prioValueElement?.textContent, 10);
  if (Number.isNaN(currentPrio)) {
    addFlash('danger', 'Unable to set prio.');
    return;
  }

  setJobPrio(jobId, currentPrio + delta, linkElement, prioValueElement);
}

function setJobPrio(jobId, newPrio, linkElement, prioValueElement = getPrioValueElement(linkElement)) {
  const body = new FormData();
  body.append('prio', newPrio);
  fetchWithCSRF(urlWithBase(`/api/v1/jobs/${jobId}/prio`), {method: 'POST', body: body})
    .then(handleJSONResponseOrThrow)
    .then(({response, json}) => {
      if (!response.ok || json.error)
        throw `Server returned ${response.status}: ${response.statusText}\n${json.error || ''}`;
      if (prioValueElement) prioValueElement.textContent = newPrio;
    })
    .catch(error => {
      addFlash('danger', `Unable to set the priority value of job ${jobId}: ${error}`);
    });
}

function renderTestSummary(data) {
  let html = (data.passed || 0) + "<i class='fa module_passed fa-star' title='modules passed'></i>";
  if (data.softfailed)
    html += ' ' + data.softfailed + "<i class='fa module_softfailed fa-star-half' title='modules with warnings'></i>";
  if (data.failed) html += ' ' + data.failed + "<i class='fa module_failed fa-star' title='modules failed'></i>";
  if (data.none) html += ' ' + data.none + "<i class='fa module_none fa-ban' title='modules skipped'></i>";
  if (data.skipped)
    html +=
      ' ' + data.skipped + "<i class='fa module_skipped fa-angle-double-right' title='modules externally skipped'></i>";
  return html;
}

function renderTestResult(data, type, row) {
  if (type !== 'display') {
    return parseInt(data.passed) * 10000 + parseInt(data.softfailed) * 100 + parseInt(data.failed);
  }

  let html = '';
  if (row.state === 'done') {
    html += renderTestSummary(data);
  } else if (row.state === 'cancelled') {
    html += "<i class='fa-solid fa-xmark' title='canceled'></i>";
  }
  let dependencyResultHtml = '';
  if (row.deps.has_parents) {
    dependencyResultHtml = row.deps.parents_ok
      ? " <i class='fa-solid fa-link' title='dependency passed'></i>"
      : " <i class='fa-solid fa-link-slash' title='dependency failed'></i>";
  }
  return '<a href="' + urlWithBase('/tests/' + row.id) + '">' + html + dependencyResultHtml + '</a>';
}

function renderTestLists() {
  // determine params for AJAX queries
  const pageQueryParams = parseQueryParams();
  const ajaxQueryParams = new URLSearchParams();
  ['limit', 'groupid', 'match', 'group_glob', 'not_group_glob', 'comment', 'job_setting'].forEach(paramName => {
    const paramValues = pageQueryParams[paramName];
    if (Array.isArray(paramValues)) {
      paramValues.forEach(paramValue => ajaxQueryParams.append(paramName, paramValue));
    }
  });
  filters.forEach(filter => {
    const param = pageQueryParams[filter];
    if (Array.isArray(param)) {
      document.getElementById(filter + 'filter').checked = parseInt(param[0]);
    }
  });

  // initialize data tables for running, scheduled and finished jobs
  new DataTable('#running', {
    order: [], // no initial resorting
    ajax: {
      url: urlWithBase('/tests/list_running_ajax?') + ajaxQueryParams.toString(),
      dataSrc: function (json) {
        // update heading when JSON is available
        let text = json.data.length + ' jobs are running';
        if (json.dynamic_job_limit !== undefined && json.dynamic_job_limit >= 0) {
          text += ' (dynamic scheduling limit: ' + json.dynamic_job_limit;
          if (json.max_running_jobs !== undefined && json.max_running_jobs >= 0) {
            text += ' / max ' + json.max_running_jobs;
          }
          text += ')';
        } else if (json.max_running_jobs !== undefined && json.max_running_jobs >= 0) {
          text += ' (limited by server config)';
        }
        document.getElementById('running_jobs_heading').textContent = text;
        return json.data;
      }
    },
    columns: [{data: 'id'}, {data: 'test'}, {data: 'progress'}, {data: 'testtime'}],
    columnDefs: [
      {
        targets: 0,
        className: 'name',
        render: renderMediumName
      },
      {
        targets: 1,
        className: 'test',
        render: renderTestName
      },
      {
        targets: 2,
        render: renderProgress
      },
      {
        targets: 3,
        className: 'time',
        render: renderTimeAgo
      }
    ]
  });
  let scheduledTotal = 0;
  new DataTable('#scheduled', {
    order: [], // no initial resorting
    ajax: {
      url: urlWithBase('/tests/list_scheduled_ajax?') + ajaxQueryParams.toString(),
      dataSrc: function (json) {
        // update heading when JSON is available
        scheduledTotal = json.total_count;
        const reasons = {};
        json.data.forEach(row => {
          if (row && row.reason) {
            reasons[row.reason] = (reasons[row.reason] || 0) + 1;
          }
        });
        let text = `${scheduledTotal} scheduled jobs`;
        if (json.blocked_count > 0) {
          text += ` (${json.blocked_count} blocked by other jobs)`;
        }
        document.getElementById('scheduled_jobs_heading').textContent = text;
        document.getElementById('scheduled_jobs_warning').classList.toggle('d-none', !json.job_skipped_by_disk_limits);

        const reasonKeys = Object.keys(reasons).sort();
        const popoverContent = reasonKeys.length
          ? `<ul>${reasonKeys.map(r => '<li>' + reasons[r] + ' job(s): ' + htmlEscape(r) + '</li>').join('')}</ul>`
          : 'No scheduling issues detected';

        const popoverIcon = document.getElementById('scheduled_jobs_help_icon');
        if (popoverIcon) {
          popoverIcon.classList.toggle('text-muted', !reasonKeys.length);
          popoverIcon.setAttribute('data-bs-content', popoverContent);

          // Update active instance if it exists
          if (window.bootstrap && bootstrap.Popover) {
            const popover = bootstrap.Popover.getInstance(popoverIcon);
            if (popover) {
              popover.setContent({'.popover-body': popoverContent});
            }
          }
        }
        return json.data;
      }
    },
    columns: [{data: 'id'}, {data: 'test'}, {data: 'prio'}, {data: 'testtime'}],
    columnDefs: [
      {
        targets: 0,
        className: 'name',
        render: renderMediumName
      },
      {
        targets: 1,
        className: 'test',
        render: renderTestName
      },
      {
        targets: 2,
        render: renderPriority
      },
      {
        targets: 3,
        className: 'time',
        render: renderTimeAgo
      }
    ],
    layout: {
      bottomStart: {
        info: {
          callback: function (settings, start, end, max, total) {
            const entries = total < max ? total : scheduledTotal;
            return `Showing ${start} to ${end} of ${entries} ${entries === 1 ? 'entry' : 'entries'}`;
          }
        }
      }
    }
  });
  const makeAjaxUrlWithFiltering = () => {
    filters.forEach(filter => {
      ajaxQueryParams.set(filter, document.getElementById(filter + 'filter').checked ? 1 : 0);
    });
    return urlWithBase('/tests/list_ajax?') + ajaxQueryParams.toString();
  };
  const table = new DataTable('#results', {
    lengthMenu: [
      [10, 25, 50],
      [10, 25, 50]
    ],
    ajax: {
      url: makeAjaxUrlWithFiltering(),
      dataSrc: function (json) {
        // update heading when JSON is available
        document.getElementById('finished_jobs_heading').textContent = 'Last ' + json.data.length + ' finished jobs';
        return json.data;
      }
    },
    order: [], // no initial resorting
    columns: [{data: 'id'}, {data: 'test'}, {data: 'result_stats'}, {data: 'testtime'}],
    columnDefs: [
      {
        targets: 0,
        className: 'name',
        render: renderMediumName
      },
      {
        targets: 1,
        className: 'test',
        render: renderTestName
      },
      {
        targets: 2,
        render: renderTestResult
      },
      {
        targets: 3,
        className: 'time',
        render: renderTimeAgoForFinished
      }
    ]
  });
  const resultsSettings = table.settings()[0];

  // register event listener to the two range filtering inputs to redraw on input
  filters.forEach(filter => {
    document.getElementById(filter + 'filter').onchange = () => {
      table.ajax.url(makeAjaxUrlWithFiltering());
      table.ajax.reload();
    };
  });

  // initialize filter for result (of finished jobs)
  const finishedJobsResultFilter = document.getElementById('finished-jobs-result-filter');
  // chosen is a jQuery plugin that triggers 'change' through jQuery only, so the
  // listener below has to be registered with jQuery while chosen is in use
  const chosenResultFilter =
    typeof jQuery !== 'undefined' && typeof jQuery.fn.chosen === 'function' ? $(finishedJobsResultFilter) : undefined;
  if (chosenResultFilter) chosenResultFilter.chosen({width: '100%'});
  // ensure the table is re-drawn when a filter is added/removed
  const onResultFilterChange = function () {
    // update data table
    table.draw();
    // update query params
    const params = parseQueryParams();
    params.resultfilter = Array.from(finishedJobsResultFilter.selectedOptions).map(opt => opt.value);
    updateQueryParams(params);
  };
  if (chosenResultFilter) chosenResultFilter.on('change', onResultFilterChange);
  else finishedJobsResultFilter.addEventListener('change', onResultFilterChange);

  // add a handler for the actual filtering
  DataTable.ext.search.push(function (settings, data, dataIndex) {
    if (settings !== resultsSettings) {
      return true; // Do not filter other tables
    }

    const selectedResults = finishedJobsResultFilter.selectedOptions;
    // don't apply filter if no result is selected
    if (!selectedResults.length) {
      return true;
    }
    // check whether actual result is contained by list of results to be filtered
    data = table.row(dataIndex).data();
    if (!data) {
      return false;
    }
    const result = data.result;
    if (!result) {
      return false;
    }
    for (let i = 0; i != selectedResults.length; ++i) {
      if (selectedResults[i].value.toLowerCase() === result) {
        return true;
      }
    }
    return false;
  });

  // apply filter from query params
  const filter = parseQueryParams().resultfilter;
  if (filter) {
    Array.from(finishedJobsResultFilter.options).forEach(opt => {
      if (filter.includes(opt.value)) opt.selected = true;
    });
    if (chosenResultFilter) chosenResultFilter.trigger('chosen:updated');
    finishedJobsResultFilter.dispatchEvent(new Event('change'));
  }

  [
    ['mouseover', highlightJobs],
    ['focusin', highlightJobs],
    ['mouseout', unhighlightJobs],
    ['focusout', unhighlightJobs]
  ].forEach(([type, handler]) =>
    document.addEventListener(type, e => {
      const target = e.target.closest('.parent_child');
      if (target && !target.contains(e.relatedTarget)) handler.call(target);
    })
  );

  setupTestButtons();
}

function setupTestButtons() {
  document.addEventListener('click', function (event) {
    const restartLink = event.target.closest('.restart');
    if (restartLink) {
      event.preventDefault();
      fetchWithCSRF(restartLink.href, {method: 'POST'})
        .then(handleJSONResponseOrThrow)
        .then(({response, json: responseJSON}) => {
          if (!response.ok || responseJSON.error)
            throw `Server returned ${response.status}: ${response.statusText}\n${responseJSON.error || ''}`;
          const flashTarget = document.getElementById('flash-messages-finished-jobs');
          if (typeof responseJSON !== 'object' || !Array.isArray(responseJSON.test_url)) {
            addFlash('danger', '<strong>Unable to restart job.</strong>', flashTarget);
            return;
          }
          showJobRestartResults(
            responseJSON,
            undefined,
            forceJobRestartViaRestartLink.bind(undefined, restartLink),
            flashTarget
          );
          const urls = responseJSON.test_url[0] || {};
          Object.entries(urls).forEach(([key, value]) => {
            // Skip to mark the job that is not shown in current page
            const jobElement = document.getElementById('job_' + key);
            if (!jobElement) {
              return;
            }
            const tr = jobElement.closest('tr');
            const td = tr.querySelector('td.test');
            const restart_link_el = td.querySelector('a.restart');
            const newLink = document.createElement('a');
            newLink.href = value;
            newLink.title = 'new test';
            newLink.textContent = '(restarted)';
            td.append(' ', newLink);
            // a job that was already restarted has no restart link left to replace
            if (!restart_link_el) {
              return;
            }
            const i = restart_link_el.querySelector('i');
            i.classList.remove('fa-rotate-left');
            restart_link_el.replaceWith(i);
          });
        })
        .catch(error => {
          console.error('Restart failed:', error);
          addFlash(
            'danger',
            `<strong>Unable to restart job:</strong> ${error}`,
            document.getElementById('flash-messages-finished-jobs')
          );
        });
    }

    const cancelLink = event.target.closest('.cancel');
    if (cancelLink) {
      event.preventDefault();
      fetchWithCSRF(cancelLink.href, {method: 'POST'})
        .then(response => {
          if (!response.ok) throw `Server returned ${response.status}: ${response.statusText}`;
          const td = cancelLink.parentElement;
          td.append(' (cancelled)');
          const i = cancelLink.querySelector('i');
          i.classList.remove('fa-circle-xmark');
          cancelLink.replaceWith(i);
        })
        .catch(error => {
          console.error('Cancel failed:', error);
          addFlash('danger', `Unable to cancel job: ${error}`);
        });
    }
  });
}

function setupResultButtons() {
  document.querySelectorAll('.restart-result').forEach(el => {
    el.addEventListener('click', function (event) {
      event.preventDefault();
      event.stopPropagation();
      restartJob(this.href, this.dataset.jobid);
    });
  });
}

function setupLazyLoadingFailedSteps() {
  // lazy-load failed steps when the tooltip is shown
  document.querySelectorAll('.failedmodule').forEach(failedModuleElement => {
    failedModuleElement.addEventListener('show.bs.tooltip', function () {
      // skip if we have already loaded failed steps before
      if (failedModuleElement.hasFailedSteps) {
        return;
      }
      failedModuleElement.hasFailedSteps = true;

      // query failed steps via AJAX
      fetch(failedModuleElement.dataset.bsAsync)
        .then(response => {
          if (!response.ok) throw `Server returned ${response.status}: ${response.statusText}`;
          return response.json();
        })
        .then(fails => {
          const tooltip = bootstrap.Tooltip.getInstance(failedModuleElement);
          // hide tooltip if we have nothing to show
          if (
            typeof fails !== 'object' ||
            fails.first_failed_step === undefined ||
            !Array.isArray(fails.failed_needles) ||
            !fails.failed_needles.length
          ) {
            failedModuleElement.dataset.bsOriginalTitle = '';
            if (tooltip) tooltip.hide();
            return;
          }

          // update href to include the first failed step
          failedModuleElement.href = failedModuleElement.href.replace(/\/1$/, '/' + fails.first_failed_step);

          // show tooltip again with updated data
          const list = fails.failed_needles.map(needle => `<li>${needle}</li>`).join('');
          failedModuleElement.dataset.bsOriginalTitle = `<p>Failed needles:</p><ul>${list}</ul>`;
          if (tooltip) tooltip.show();
        })
        .catch(() => {
          // hide tooltip on error
          failedModuleElement.hasFailedSteps = false;
          const tooltip = bootstrap.Tooltip.getInstance(failedModuleElement);
          if (tooltip) tooltip.hide();
        });
    });
  });
}

function showJobDependency(deps) {
  const parents = deps.parents;
  const children = deps.children;
  const depsTooltip = [];
  const result = {};
  depsTooltip.quantify = function (quantity, singular, plural) {
    if (quantity) {
      this.push([quantity, quantity === 1 ? singular : plural].join(' '));
    }
  };
  depsTooltip.quantify(parents.Chained.length, 'chained parent', 'chained parents');
  depsTooltip.quantify(parents['Directly chained'].length, 'directly chained parent', 'directly chained parents');
  depsTooltip.quantify(parents.Parallel.length, 'parallel parent', 'parallel parents');
  depsTooltip.quantify(children.Chained.length, 'chained child', 'chained children');
  depsTooltip.quantify(children['Directly chained'].length, 'directly chained child', 'directly chained children');
  depsTooltip.quantify(children.Parallel.length, 'parallel child', 'parallel children');
  if (depsTooltip.length) {
    const childrenToHighlight = children.Parallel.concat(children.Chained, children['Directly chained']);
    const parentsToHighlight = parents.Parallel.concat(parents.Chained, parents['Directly chained']);
    result.title = depsTooltip.join(', ');
    result['data-children'] = childrenToHighlight;
    result['data-parents'] = parentsToHighlight;
  }
  return result;
}

document.addEventListener('click', function (event) {
  const target = event.target.closest('.copy-jobid');
  if (target) {
    event.preventDefault();
    navigator.clipboard.writeText(target.dataset.jobid);
  }
});
