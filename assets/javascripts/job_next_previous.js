function setupJobNextPrevious() {
  if (document.querySelector('#job_next_previous_table > tbody')) {
    return; // skip if already initialized
  }

  const params = parseQueryParams();

  const setPage = function (json) {
    // Seems an issue in case of displayStart is not an integer multiple of the pageLength
    // Calculate and start the page with current job
    const current_index = json.data
      .map(function (n) {
        return n.iscurrent;
      })
      .indexOf(1);
    const page = Math.min(Math.max(0, Math.floor(current_index / table.page.len())), table.page.info().pages);
    table.page(page).draw('page');
  };

  const tableElement = document.getElementById('job_next_previous_table');
  const strictToggle = document.getElementById('next_previous_strict');
  if (strictToggle && params.strict && params.strict[0] === '1') {
    strictToggle.checked = true; // restore the shared/bookmarked strict view
  }
  const table = $(tableElement).DataTable({
    ajax: {
      url: tableElement.dataset.ajaxUrl,
      data: function (d) {
        if (typeof params.previous_limit != 'undefined') {
          d.previous_limit = params.previous_limit.toString();
        }
        if (typeof params.next_limit != 'undefined') {
          d.next_limit = params.next_limit.toString();
        }
        if (strictToggle && strictToggle.checked) {
          d.strict = '1';
        }
      }
    },
    paging: true,
    ordering: false,
    deferRender: true,
    columns: [{width: '5%'}, {data: 'result'}, {data: 'build'}, {data: 'worker'}, {data: 'finished'}],
    rowCallback: function (row, data) {
      // set the colspan attribute and hide additional columns if a note is present
      // note: DataTables does not seem to provide an API for this except for headers.
      if (data.note === undefined) {
        return;
      }
      const cells = row.children;
      if (cells.length > 2) {
        cells[1].colSpan = cells.length - 1;
        cells[1].style.textAlign = 'center';
        while (cells.length > 2) {
          row.removeChild(row.lastElementChild);
        }
      }
    },
    processing: false,
    order: false,
    columnDefs: [
      {targets: 0, render: renderMarks},
      {
        targets: 1,
        createdCell: function (td, cellData, rowData, row, col) {
          $(td).attr('id', 'res_' + rowData.id);
        },
        render: renderJobResults
      },
      {targets: 2, render: renderBuild},
      {targets: 3, render: renderWorker},
      {targets: 4, render: renderFinishTime}
    ],
    initComplete: function (settings, json) {
      setPage(json);
    }
  });
  tableElement.addEventListener('draw.dt', function () {
    setupLazyLoadingFailedSteps();
    document.querySelectorAll('[data-bs-toggle="tooltip"]').forEach(e => new bootstrap.Tooltip(e));
  });
  if (strictToggle) {
    strictToggle.addEventListener('change', function () {
      const p = parseQueryParams();
      if (strictToggle.checked) {
        p.strict = ['1'];
      } else {
        delete p.strict;
      }
      updateQueryParams(p); // keep the view bookmarkable/shareable
      table.ajax.reload();
    });
  }
}

function renderMarks(data, type, row) {
  if (row.note) {
    return '';
  }
  let html = '<span class="badge text-bg-primary float-right" title="';
  if (row.iscurrent == 1 && row.islatest == 1) {
    html += 'Current & Latest job">C&amp;L</span>';
  } else if (row.iscurrent == 1) {
    html += 'Current job">C</span>';
  } else if (row.islatest == 1) {
    html += 'Latest job">L</span>';
  }
  return html;
}

function renderJobResults(data, type, row) {
  if (row.note) {
    return row.note;
  }
  let html = '';
  // job status
  html += '<span id="res-' + row.id + '">';
  html += '<a href="' + urlWithBase('/tests/' + row.id) + '">';
  if (row.result == 'none' && (row.state == 'running' || row.state == 'scheduled')) {
    html += '<i class="status fa-solid fa-circle state_' + row.state + '" title="' + row.state + '"></i>';
  } else {
    html += '<i class="status fa-solid fa-circle result_' + row.result + '" title="Done: ' + row.result + '"></i>';
  }
  html += '</a>\n</span>';
  // job failed modules
  let limit = 25;
  let count = 0;
  for (const i in row.failedmodules) {
    if (count++) {
      const more = row.failedmodules.length - count + 1;
      if (more > 0 && limit < 12) {
        html += '<span title="';
        for (let j = i; j < row.failedmodules.length; j++) {
          html += '- ' + htmlEscape(row.failedmodules[j]) + '\n';
        }
        html += '">+' + more + '</span>';
        break;
      }
    }
    const async_url = urlWithBase('/tests/' + row.id + '/modules/' + htmlEscape(row.failedmodules[i]) + '/fails');
    html += '<a data-bs-toggle="tooltip" data-placement="top" ';
    html += 'data-container="#res_' + row.id + '" ';
    html += 'data-async="' + async_url + '" ';
    html +=
      "title=\"<i class='fa-solid fa-sync fa-spin fa-2x fa-fw'></i><span class='visually-hidden'>Loading...</span>\"";
    html += 'class="failedmodule" ';
    html += 'href="' + urlWithBase('/tests/' + row.id + '#step/' + htmlEscape(row.failedmodules[i]) + '/1') + '">';
    html += '<span title="' + htmlEscape(row.failedmodules[i]) + '">' + htmlEscape(row.failedmodules[i]) + '</span>';
    html += '</a>';
    if (row.failedmodules[i].length > limit) {
      limit -= limit;
    } else {
      limit -= row.failedmodules[i].length + 2;
    }
  }

  // job bugs, comments and label
  if (row.comment_data) {
    html += renderComments(row);
  }
  html += renderRestarts(row);
  return html;
}

function renderBuild(data, type, row) {
  const link = urlWithBase('/tests/overview?distri=' + row.distri + '&version=' + row.version + '&build=' + row.build);
  return "<a href='" + link + "'>" + row.build + '</a>';
}

function renderFinishTime(data, type, row) {
  let html = '';
  if (data != null) {
    html += '<abbr class="timeago" title="' + data + '">' + timeago.format(data) + ' </abbr>';
    html += '( ' + row.duration + ' )';
  } else {
    if (row.state == 'running' || row.state == 'scheduled') {
      html += 'Not yet: ' + row.state;
    }
  }
  return html;
}

function renderWorker(data, type, row) {
  if (!data) {
    return '';
  }
  const link = urlWithBase(`/admin/workers/${encodeURIComponent(data.id)}`);
  return `<a href="${link}">${htmlEscape(data.name)}</a>`;
}

function triggerJobNextPrevious() {
  document.getElementById('next-and-prev-tab-link').addEventListener('show.bs.tab', setupJobNextPrevious);
  if (window.location.hash === '#next_previous') {
    setupJobNextPrevious();
  }
}
window.setupJobNextPrevious = setupJobNextPrevious;
window.renderMarks = renderMarks;
window.renderJobResults = renderJobResults;
window.renderBuild = renderBuild;
window.renderFinishTime = renderFinishTime;
window.triggerJobNextPrevious = triggerJobNextPrevious;
