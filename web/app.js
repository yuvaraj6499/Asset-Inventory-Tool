const state = {
    applications: [],
    customApplications: [],
    modules: [],
    services: [],
    computers: [],
    scanId: null,
    pollTimer: null,
    results: [],
    sortField: 'ComputerName',
    sortDirection: 'asc',
    issuesOnly: false,
    collapsedCategories: new Set(),
    resultFilters: {},
    expectedComputerCount: 0,
    selectedModuleIds: [],
    selectedApplicationCount: 0,
    groupMode: 'category'
};

const $ = selector => document.querySelector(selector);
const $$ = selector => Array.from(document.querySelectorAll(selector));

function escapeHtml(value) {
    const node = document.createElement('div');
    node.textContent = value == null ? '' : String(value);
    return node.innerHTML;
}

async function api(path, options = {}) {
    const response = await fetch(path, {
        ...options,
        headers: {
            'Content-Type': 'application/json',
            ...(options.headers || {})
        }
    });
    const contentType = response.headers.get('content-type') || '';
    const body = contentType.includes('application/json') ? await response.json() : await response.text();
    if (!response.ok) {
        throw new Error(body.error || body || `${response.status} ${response.statusText}`);
    }
    return body;
}

function showPage(name) {
    $$('.page').forEach(page => page.classList.toggle('active', page.id === `${name}-page`));
    $$('.step').forEach(step => step.classList.toggle('active', step.dataset.page === name));
    if (name === 'scan') updateScanSummary();
    if (name === 'reports') {
        loadCompletedScans();
        loadReports();
    }
    window.scrollTo({ top: 0, behavior: 'smooth' });
}

function notify(message, isError = false) {
    const toast = $('#toast');
    toast.textContent = message;
    toast.classList.toggle('error', isError);
    toast.classList.add('show');
    window.clearTimeout(notify.timer);
    notify.timer = window.setTimeout(() => toast.classList.remove('show'), 4000);
}

function parseComputers(text) {
    const seen = new Set();
    return text.split(/\r?\n|,/)
        .map(value => value.trim())
        .filter(value => {
            const key = value.toLocaleUpperCase();
            if (!value || seen.has(key)) return false;
            seen.add(key);
            return true;
        });
}

function updateComputers() {
    state.computers = parseComputers($('#computerInput').value);
    $('#computerCount').textContent = state.computers.length;
    $('#computerMessage').textContent = state.computers.length
        ? `${state.computers.length} unique computer name${state.computers.length === 1 ? '' : 's'} ready.`
        : 'No computers selected.';
}

function renderApplications() {
    const items = [...state.applications, ...state.customApplications];
    $('#applicationList').innerHTML = items.length ? items.map(application => `
        <label class="application-option">
            <input type="checkbox" class="application-checkbox" value="${escapeHtml(application.id)}" ${application.enabled ? 'checked' : ''}>
            <span>
                <strong>${escapeHtml(application.displayName)}</strong>
                <small>${escapeHtml(application.matchType)} - ${escapeHtml((application.names || []).join(', '))}</small>
            </span>
        </label>
    `).join('') : '<div class="empty-state">No application definitions found.</div>';
}

function selectedApplications() {
    const ids = $$('.application-checkbox:checked').map(input => input.value);
    return {
        ids: ids.filter(id => !id.startsWith('custom:')),
        custom: state.customApplications.filter(item => ids.includes(item.id)),
        allInstalled: $('#allInstalled').checked,
        findSimilar: $('#findSimilar').checked
    };
}

function selectedModules() {
    return $$('.module-checkbox:checked').map(input => input.value);
}

function selectedServiceNames() {
    const selectedIds = $$('.service-checkbox:checked').map(input => input.value);
    return state.services
        .filter(service => selectedIds.includes(service.id))
        .flatMap(service => service.names || []);
}

function renderModules() {
    $('#moduleList').innerHTML = state.modules.length ? state.modules.map(module => `
        <label class="application-option">
            <input type="checkbox" class="module-checkbox" value="${escapeHtml(module.id)}" ${module.enabled ? 'checked' : ''}>
            <span>
                <strong>${escapeHtml(module.displayName)}</strong>
                <small>${escapeHtml(module.description)}</small>
            </span>
        </label>
    `).join('') : '<div class="empty-state">No inventory modules found.</div>';

    $('#serviceSelection').innerHTML = `
        <h3>Service checks</h3>
        <div class="application-list">${state.services.map(service => `
            <label class="application-option">
                <input type="checkbox" class="service-checkbox" value="${escapeHtml(service.id)}" checked>
                <span><strong>${escapeHtml(service.displayName)}</strong><small>${escapeHtml((service.names || []).join(', '))}</small></span>
            </label>
        `).join('')}</div>`;
}

function updateScanSummary() {
    const selected = selectedApplications();
    updateComputers();
    $('#scanTargetCount').textContent = state.computers.length;
    $('#scanApplicationCount').textContent = selectedModules().length;
}

function statusClass(status) {
    if (['Installed', 'Collected', 'Completed', 'Running'].includes(status)) return 'ok';
    if (['Multiple Matches', 'Similar Name Found', 'Warning', 'Attention'].includes(status)) return 'warning';
    return 'bad';
}

function isActionableIssue(item) {
    const status = String(item.Status || '');
    return [
        'Not Installed',
        'Information Unavailable',
        'Access Denied',
        'Connection Failed',
        'Query Failed',
        'Warning',
        'Attention',
        'Similar Name Found',
        'Multiple Matches'
    ].includes(status);
}

function renderResults() {
    const columns = [
        { field: 'ComputerName', label: 'Computer' },
        { field: 'ApplicationName', label: 'Item / Metric' },
        { field: 'Version', label: 'Version / Value' },
        { field: 'Publisher', label: 'Publisher / Unit' },
        { field: 'InstallDate', label: 'Installed date' },
        { field: 'Status', label: 'Status' },
        { field: 'Error', label: 'Action / Error' }
    ];
    const valueFor = (item, field) => {
        if (field === 'ApplicationName') return item.ApplicationName || `${item.ItemName || item.RequestedName || ''} ${item.Metric || ''}`;
        if (field === 'Version') return item.Version || item.Value || '';
        if (field === 'Publisher') return item.Publisher || item.Unit || '';
        return item[field] || '';
    };
    const filtered = state.results
        .filter(item => !state.issuesOnly || isActionableIssue(item))
        .filter(item => columns.every(column =>
            String(valueFor(item, column.field)).toLocaleLowerCase().includes(
                String(state.resultFilters[column.field] || '').toLocaleLowerCase()
            )
        ))
        .sort((left, right) => {
            const leftValue = String(valueFor(left, state.sortField));
            const rightValue = String(valueFor(right, state.sortField));
            return leftValue.localeCompare(
                rightValue,
                undefined,
                { numeric: true, sensitivity: 'base' }
            ) * (state.sortDirection === 'asc' ? 1 : -1);
        });
    const installedOrCollected = state.results.filter(item =>
        ['Installed', 'Collected', 'Completed', 'Running'].includes(String(item.Status || ''))
    ).length;
    const missingOrUnavailable = state.results.filter(item =>
        ['Not Installed', 'Information Unavailable', 'Access Denied', 'Connection Failed', 'Query Failed'].includes(String(item.Status || ''))
    ).length;
    const warnings = state.results.filter(item =>
        ['Warning', 'Attention', 'Similar Name Found', 'Multiple Matches'].includes(String(item.Status || ''))
    ).length;
    $('#resultCount').textContent = `${filtered.length} shown / ${state.results.length} total`;
    $('#installedCount').textContent = installedOrCollected;
    $('#missingCount').textContent = missingOrUnavailable;
    $('#warningCount').textContent = warnings;
    const groups = filtered.reduce((output, item) => {
        const category = state.groupMode === 'system'
            ? item.ComputerName || 'Unknown computer'
            : item.Category || 'Application Inventory';
        (output[category] ||= []).push(item);
        return output;
    }, {});
    const selectedComputerCount = state.expectedComputerCount || state.computers.length;
    updateCompletionSummary();
    $('#resultSections').innerHTML = state.results.length ? `
        <div class="table-wrap unified-results">
            <table>
                <thead><tr>${columns.map(column => `
                    <th>
                        <button class="sort-button ${state.sortField === column.field ? 'active' : ''}" data-sort="${column.field}">
                            ${escapeHtml(column.label)} <span>${state.sortField === column.field ? state.sortDirection === 'asc' ? '▲' : '▼' : ''}</span>
                        </button>
                        <input class="column-filter" data-filter="${column.field}" list="filter-${column.field}" value="${escapeHtml(state.resultFilters[column.field] || '')}" placeholder="Select or type">
                        <datalist id="filter-${column.field}">
                            ${[...new Set(state.results.map(item => String(valueFor(item, column.field))).filter(Boolean))].sort().map(value =>
                                `<option value="${escapeHtml(value)}"></option>`
                            ).join('')}
                        </datalist>
                    </th>
                `).join('')}</tr></thead>
                <tbody>
                    ${Object.keys(groups).length ? Object.entries(groups).map(([category, records]) => {
                        const collapsed = state.collapsedCategories.has(category);
                        const checkedComputers = new Set(records.map(item => item.ComputerName).filter(Boolean)).size;
                        const installedApplications = records.filter(item =>
                            ['Installed', 'Multiple Matches'].includes(item.Status)
                        ).length;
                        const missingApplications = records.filter(item => item.Status === 'Not Installed').length;
                        const applicationErrors = records.filter(item =>
                            ['Information Unavailable', 'Access Denied', 'Connection Failed', 'Query Failed'].includes(item.Status)
                        ).length;
                        const categoryCount = state.groupMode === 'system'
                            ? `${new Set(records.map(item => item.Category || 'Application Inventory')).size} / ${state.selectedModuleIds.length} modules completed`
                            : category === 'Application Inventory'
                                ? `${installedApplications} installed / ${missingApplications} not installed / ${applicationErrors} query errors · ${records.length} of ${selectedComputerCount * state.selectedApplicationCount} checks`
                                : `${checkedComputers} / ${selectedComputerCount} computers checked`;
                        return `
                            <tr class="category-heading-row">
                                <td colspan="${columns.length}">
                                    <button class="category-toggle compact" data-category="${escapeHtml(category)}" aria-expanded="${!collapsed}">
                                        <span class="category-arrow">${collapsed ? '▶' : '▼'}</span>
                                        <strong>${escapeHtml(category)}</strong>
                                        <span>${categoryCount}</span>
                                    </button>
                                </td>
                            </tr>
                            ${collapsed ? '' : records.map(item => `
                                <tr class="${isActionableIssue(item) ? statusClass(item.Status) === 'bad' ? 'critical-row' : 'suggestion-row' : ''}">
                                    <td><strong>${escapeHtml(item.ComputerName)}</strong></td>
                                    <td><strong>${escapeHtml(state.groupMode === 'system' ? `${item.Category || 'Application Inventory'} · ${item.ApplicationName || item.ItemName || item.RequestedName || ''}` : item.ApplicationName || item.ItemName || item.RequestedName || '')}</strong>${item.Metric ? `<small class="cell-detail">${escapeHtml(item.Metric)}</small>` : ''}</td>
                                    <td class="multiline-cell">${escapeHtml(item.Version || item.Value || '—')}</td>
                                    <td>${escapeHtml(item.Publisher || item.Unit || '')}</td>
                                    <td>${escapeHtml(item.InstallDate || '')}</td>
                                    <td><span class="status ${statusClass(item.Status)}">${escapeHtml(item.Status)}</span></td>
                                    <td class="error-cell">${escapeHtml(item.Error || '')}</td>
                                </tr>
                            `).join('')}
                        `;
                    }).join('') : `
                        <tr>
                            <td colspan="${columns.length}" class="empty-cell">
                                No rows match the current filters.
                                <button class="text-button inline-clear-filters" type="button">Clear filters</button>
                            </td>
                        </tr>
                    `}
                </tbody>
            </table>
        </div>
    ` : '<div class="empty-state">No matching results.</div>';
    bindResultControls();
}

function clearColumnFilters() {
    state.resultFilters = {};
    state.issuesOnly = false;
    $('#showIssuesOnly').classList.remove('active');
    $('#showIssuesOnly').textContent = 'Show actionable issues only';
    renderResults();
}

function setResults(results) {
    state.results = results || [];
    renderResults();
}

function updateCompletionSummary() {
    const selectedSystems = state.expectedComputerCount || state.computers.length;
    const selectedModules = state.selectedModuleIds.length;
    const computersWithRows = new Set(state.results.map(item => item.ComputerName).filter(Boolean));
    const computerErrors = new Set(state.results
        .filter(item => ['Information Unavailable', 'Access Denied', 'Connection Failed', 'Query Failed'].includes(item.Status))
        .map(item => item.ComputerName)
        .filter(Boolean));
    const moduleErrors = new Set(state.results
        .filter(item => ['Information Unavailable', 'Access Denied', 'Connection Failed', 'Query Failed'].includes(item.Status))
        .map(item => item.Category || 'Application Inventory')
        .filter(Boolean));
    const modulesWithRows = new Set(state.results.map(item => item.Category || 'Application Inventory'));
    const completeSystems = Math.max(0, computersWithRows.size - computerErrors.size);
    const modulesCompleted = Math.max(0, modulesWithRows.size - moduleErrors.size);
    $('#systemCompletion').textContent = `${selectedSystems} selected · ${computersWithRows.size} completed · ${computerErrors.size} with errors`;
    $('#moduleCompletion').textContent = `${selectedModules} selected · ${modulesWithRows.size} completed · ${moduleErrors.size} with errors`;
    $('#overallCompletion').textContent = selectedSystems === 0
        ? 'Not started'
        : computerErrors.size > 0 || moduleErrors.size > 0
            ? `${completeSystems} completed cleanly; ${computerErrors.size} completed with errors`
            : `${completeSystems} / ${selectedSystems} systems completed cleanly · ${modulesCompleted} / ${selectedModules} modules`;
    $('#overallCompletion').className = `completion-state ${computerErrors.size || moduleErrors.size ? 'has-errors' : 'clean'}`;
}

async function loadLiveResults(stateData) {
    if (Array.isArray(stateData.results)) setResults(stateData.results);
}

async function pollScan() {
    if (!state.scanId) return;
    try {
        const scan = await api(`/api/scans/${encodeURIComponent(state.scanId)}`);
        const completed = Number(scan.completed || 0);
        const total = Number(scan.total || state.computers.length || 1);
        state.expectedComputerCount = total;
        $('#scanCompleted').textContent = completed;
        $('#scanFailed').textContent = Number(scan.failed || 0);
        $('#scanProgress').style.width = `${Math.min(100, (completed / Math.max(1, total)) * 100)}%`;
        $('#scanState').textContent = scan.status === 'Running'
            ? `Running on: ${(scan.currentComputers || []).join(', ') || 'waiting for the next target'}`
            : `${scan.status}${scan.error ? ` — ${scan.error}` : ''}`;
        if (Array.isArray(scan.results)) {
            setResults(scan.results);
        }

        if (['Completed', 'Cancelled', 'Failed'].includes(scan.status)) {
            window.clearInterval(state.pollTimer);
            state.pollTimer = null;
            $('#startScan').disabled = false;
            $('#cancelScan').disabled = true;
            await loadLiveResults(scan);
            loadReports();
            notify(scan.status === 'Completed' ? 'Inventory scan completed.' : `Scan ${scan.status.toLowerCase()}.`, scan.status === 'Failed');
        }
    } catch (error) {
        $('#scanState').textContent = `Status check failed: ${error.message}`;
    }
}

async function startScan() {
    updateScanSummary();
    if (!state.computers.length) {
        showPage('computers');
        notify('Add at least one computer before scanning.', true);
        return;
    }
    const selected = selectedApplications();
    const modules = selectedModules();
    state.selectedModuleIds = modules;
    state.selectedApplicationCount = modules.includes('applications')
        ? selected.ids.length + selected.custom.length
        : 0;
    state.expectedComputerCount = state.computers.length;
    if (!modules.length) {
        showPage('configure');
        notify('Select at least one inventory module.', true);
        return;
    }
    if (modules.includes('applications') && !selected.ids.length && !selected.custom.length && !selected.allInstalled) {
        showPage('configure');
        notify('Select at least one application check.', true);
        return;
    }

    try {
        $('#startScan').disabled = true;
        $('#cancelScan').disabled = false;
        $('#scanProgress').style.width = '0';
        $('#scanCompleted').textContent = '0';
        $('#scanFailed').textContent = '0';
        $('#scanState').textContent = 'Starting scan…';
        state.resultFilters = {};
        state.collapsedCategories.clear();
        setResults([]);
        const response = await api('/api/scans', {
            method: 'POST',
            body: JSON.stringify({
                computers: state.computers,
                applicationIds: selected.ids,
                customApplications: selected.custom,
                allInstalled: selected.allInstalled,
                findSimilar: selected.findSimilar,
                modules,
                serviceNames: selectedServiceNames()
            })
        });
        state.scanId = response.id;
        state.pollTimer = window.setInterval(pollScan, 750);
        pollScan();
    } catch (error) {
        $('#startScan').disabled = false;
        $('#cancelScan').disabled = true;
        $('#scanState').textContent = `Could not start scan: ${error.message}`;
        notify(error.message, true);
    }
}

async function cancelScan() {
    if (!state.scanId) return;
    try {
        await api(`/api/scans/${encodeURIComponent(state.scanId)}/cancel`, { method: 'POST', body: '{}' });
        $('#cancelScan').disabled = true;
        $('#scanState').textContent = 'Cancellation requested…';
    } catch (error) {
        notify(error.message, true);
    }
}

function formatBytes(bytes) {
    if (bytes < 1024) return `${bytes} B`;
    if (bytes < 1048576) return `${(bytes / 1024).toFixed(1)} KB`;
    return `${(bytes / 1048576).toFixed(1)} MB`;
}

async function loadReports() {
    try {
        const data = await api('/api/reports');
        $('#reportRows').innerHTML = data.reports.length ? data.reports.map(report => `
            <tr>
                <td><strong>${escapeHtml(report.Name)}</strong></td>
                <td>${escapeHtml(new Date(report.LastWriteTime).toLocaleString())}</td>
                <td>${formatBytes(report.Length)}</td>
                <td class="report-downloads">${(report.Files || []).map(file =>
                    `<a class="download-link" href="/api/reports/${encodeURIComponent(file.Name)}">${escapeHtml(file.Extension.replace('.', '').toUpperCase())}</a>`
                ).join('')}</td>
            </tr>
        `).join('') : '<tr><td colspan="4" class="empty-cell">No reports have been created.</td></tr>';
    } catch (error) {
        $('#reportRows').innerHTML = `<tr><td colspan="4" class="empty-cell">${escapeHtml(error.message)}</td></tr>`;
    }
}

async function loadCompletedScans() {
    try {
        const data = await api('/api/completed-scans');
        $('#reportScan').innerHTML = '<option value="">Select a completed scan</option>' +
            (data.scans || []).map(scan =>
                `<option value="${escapeHtml(scan.Id)}">${escapeHtml(scan.Id)} - ${escapeHtml(scan.Status)} - ${escapeHtml(new Date(scan.FinishedAt).toLocaleString())}</option>`
            ).join('');
        if (state.scanId && (data.scans || []).some(scan => scan.Id === state.scanId)) {
            $('#reportScan').value = state.scanId;
        }
    } catch (error) {
        notify(error.message, true);
    }
}

async function generateReport() {
    const scanId = $('#reportScan').value;
    if (!scanId) {
        notify('Select a completed scan first.', true);
        return;
    }
    try {
        const report = await api('/api/reports', {
            method: 'POST',
            body: JSON.stringify({
                scanId,
                format: $('#reportFormat').value
            })
        });
        loadReports();
        notify(`${report.name} generated.`);
        window.location.href = report.downloadUrl;
    } catch (error) {
        notify(error.message, true);
    }
}

async function initialize() {
    try {
        const [configuration, moduleConfiguration] = await Promise.all([
            api('/api/applications'),
            api('/api/modules')
        ]);
        state.applications = configuration.applications || [];
        state.modules = moduleConfiguration.modules || [];
        state.services = moduleConfiguration.services || [];
        renderApplications();
        renderModules();
    } catch (error) {
        $('#applicationList').innerHTML = `<div class="empty-state">${escapeHtml(error.message)}</div>`;
        notify(`Could not load application definitions: ${error.message}`, true);
    }
}

$$('.step').forEach(button => button.addEventListener('click', () => showPage(button.dataset.page)));
$$('[data-next]').forEach(button => button.addEventListener('click', () => showPage(button.dataset.next)));
$$('[data-back]').forEach(button => button.addEventListener('click', () => showPage(button.dataset.back)));
$('#computerInput').addEventListener('input', updateComputers);
$('#computerFile').addEventListener('change', async event => {
    const file = event.target.files[0];
    if (!file) return;
    $('#computerInput').value = parseComputers(`${$('#computerInput').value}\n${await file.text()}`).join('\n');
    updateComputers();
    notify(`Imported ${file.name}.`);
    event.target.value = '';
});
$('#clearComputers').addEventListener('click', () => {
    $('#computerInput').value = '';
    updateComputers();
});
$('#selectAllApplications').addEventListener('click', () => {
    $$('.application-checkbox').forEach(input => { input.checked = true; });
});
$('#clearAllApplications').addEventListener('click', () => {
    $$('.application-checkbox').forEach(input => { input.checked = false; });
    $('#allInstalled').checked = false;
    $('#findSimilar').checked = false;
});
$('#selectAllModules').addEventListener('click', () => {
    $$('.module-checkbox').forEach(input => { input.checked = true; });
});
$('#clearAllModules').addEventListener('click', () => {
    $$('.module-checkbox').forEach(input => { input.checked = false; });
});
$('#addCustomApplication').addEventListener('click', () => {
    const displayName = $('#customName').value.trim();
    if (!displayName) {
        notify('Enter a custom application display name.', true);
        return;
    }
    state.customApplications.push({
        id: `custom:${crypto.randomUUID()}`,
        displayName,
        names: [$('#customSearch').value.trim() || displayName],
        publishers: $('#customPublisher').value.trim() ? [$('#customPublisher').value.trim()] : [],
        matchType: $('#customMatchType').value,
        enabled: true
    });
    ['#customName', '#customSearch', '#customPublisher'].forEach(selector => { $(selector).value = ''; });
    renderApplications();
    notify(`${displayName} added for this scan.`);
});
$('#startScan').addEventListener('click', startScan);
$('#cancelScan').addEventListener('click', cancelScan);
function bindResultControls() {
    $$('.inline-clear-filters').forEach(button => button.addEventListener('click', clearColumnFilters));
    $$('.category-toggle').forEach(button => button.addEventListener('click', () => {
        const category = button.dataset.category;
        if (state.collapsedCategories.has(category)) state.collapsedCategories.delete(category);
        else state.collapsedCategories.add(category);
        renderResults();
    }));
    $$('.column-filter').forEach(input => input.addEventListener('input', event => {
        state.resultFilters[event.target.dataset.filter] = event.target.value;
        const caret = event.target.selectionStart;
        renderResults();
        const replacement = document.querySelector(`[data-filter="${event.target.dataset.filter}"]`);
        if (replacement) {
            replacement.focus();
            replacement.setSelectionRange(caret, caret);
        }

    }));
    $$('.sort-button').forEach(button => button.addEventListener('click', () => {
        const field = button.dataset.sort;
        if (state.sortField === field) state.sortDirection = state.sortDirection === 'asc' ? 'desc' : 'asc';
        else {
            state.sortField = field;
            state.sortDirection = 'asc';
        }
        renderResults();
    }));
}
$('#showIssuesOnly').addEventListener('click', () => {
    state.issuesOnly = !state.issuesOnly;
    $('#showIssuesOnly').classList.toggle('active', state.issuesOnly);
    $('#showIssuesOnly').textContent = state.issuesOnly ? 'Show all results' : 'Show actionable issues only';
    renderResults();
});
$('#clearColumnFilters').addEventListener('click', clearColumnFilters);
$$('[data-group-mode]').forEach(button => button.addEventListener('click', () => {
    state.groupMode = button.dataset.groupMode;
    state.collapsedCategories.clear();
    $$('[data-group-mode]').forEach(item => item.classList.toggle('active', item === button));
    renderResults();
}));
$('#refreshReports').addEventListener('click', loadReports);
$('#generateReport').addEventListener('click', generateReport);

initialize();
updateComputers();
setResults([]);
