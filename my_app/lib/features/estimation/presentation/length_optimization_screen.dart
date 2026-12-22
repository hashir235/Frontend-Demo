import 'dart:async';

import 'package:flutter/material.dart';
import 'package:my_app/core/downloads/pdf_download_workflow.dart';

import '../data/optimization_api_client.dart';

import '../../../core/theme/app_theme.dart';
import '../../flow_nav/models/flow_step.dart';
import '../../flow_nav/presentation/flow_progress_bar.dart';
import '../../../shared/widgets/app_hero_header.dart';
import '../../../shared/widgets/app_screen_shell.dart';
import '../../../shared/widgets/bottom_action_bar.dart';
import '../../../shared/widgets/metric_card.dart';
import '../../../shared/widgets/next_step_action.dart';
import '../../../shared/widgets/project_meta_strip.dart';
import '../../../shared/widgets/section_surface_card.dart';
import '../../../shared/format/cut_length.dart';
import '../../../shared/format/suter_half.dart';
import '../../../shared/widgets/state_message_card.dart';
import '../data/optimization_repository.dart';
import '../models/cutting_report.dart';
import '../models/optimization_error_text.dart';
import '../models/window_material.dart';
import '../widgets/cut_layout_bar.dart';
import '../models/window_review_item.dart';
import '../models/window_size_label.dart';
import '../state/estimate_session_store.dart';
import 'rate_review_screen.dart';
import 'section_recalculation_screen.dart';
import '../../help_videos/tutorial_videos.dart';

typedef MaterialSelectionBuilder =
    Widget Function(
      BuildContext context,
      String? projectId,
      String projectName,
      String projectLocation,
    );

class LengthOptimizationScreen extends StatefulWidget {
  final EstimateSessionStore session;
  final List<WindowReviewItem> items;
  final String? projectId;
  final String projectName;
  final String projectLocation;
  final String requestContext;
  final OptimizationRepository? repository;
  final MaterialSelectionBuilder? materialSelectionBuilder;
  final bool showPdfActions;

  /// The cutting report, already worked out -- by Review's one press to Bill
  /// Inputs, which runs this step on the way. Null to run it here.
  final CuttingReport? initialReport;

  const LengthOptimizationScreen({
    super.key,
    required this.session,
    required this.items,
    this.projectId,
    required this.projectName,
    required this.projectLocation,
    this.requestContext = 'estimation',
    this.repository,
    this.materialSelectionBuilder,
    this.showPdfActions = true,
    this.initialReport,
  });

  @override
  State<LengthOptimizationScreen> createState() =>
      _LengthOptimizationScreenState();
}

class _LengthOptimizationScreenState extends State<LengthOptimizationScreen> {
  late final OptimizationRepository _repository;
  CuttingReport? _report;
  String? _errorMessage;
  bool _isLoading = true;
  String? _selectedSectionKey;
  final Set<String> _markedCutRowKeys = <String>{};
  Timer? _elapsedTimer;
  DateTime? _calculationStartedAt;
  int _elapsedSeconds = 0;
  int _progressPercent = 0;

  bool get _canProceedToMaterialSelection {
    final CuttingReport? report = _report;
    return !_isLoading &&
        _errorMessage == null &&
        report != null &&
        report.ok &&
        report.sections.isNotEmpty;
  }

  bool get _canRecalculateSection => _selectedSection != null;

  CuttingReportSection? get _selectedSection {
    final CuttingReport? report = _report;
    if (report == null || report.sections.isEmpty) {
      return null;
    }
    final String? selectedKey = _selectedSectionKey;
    if (selectedKey == null) {
      return report.sections.first;
    }
    for (final CuttingReportSection section in report.sections) {
      // Matched on the whole identity: two piles can share a profile name.
      if (section.key == selectedKey) {
        return section;
      }
    }
    return report.sections.first;
  }

  /// The window's size, width first and the half as ½ (see [WindowSizeLabel]).
  String _winSizeForCut(CuttingReportCut cut) => WindowSizeLabel.shown(cut.dimension);

  String _pieceSymbolForCut(CuttingReportCut cut) {
    final int pipeIndex = cut.label.lastIndexOf('|');
    if (pipeIndex == -1 || pipeIndex + 1 >= cut.label.length) {
      return '--';
    }
    final String symbol = cut.label.substring(pipeIndex + 1).trim();
    return symbol.isEmpty ? '--' : symbol;
  }

  String _stockDisplayInFeet(double stockLenFt) {
    final String fixed = stockLenFt.toStringAsFixed(2);
    final String compact = fixed
        .replaceFirst(RegExp(r'0+$'), '')
        .replaceFirst(RegExp(r'\.$'), '');
    return '$compact ft';
  }

  /// Length figures (stock, used, total) for an inch.sutter fabrication run are
  /// shown in the fuller "feet' inch'' sutter'''" form the workshop reads off a
  /// tape — e.g. 3.196 ft -> 3' 2'' 3'''. (Cut sizes stay in plain inch.sutter
  /// from the engine.)
  ///
  /// The conversion itself lives in CutLength, because the formula screen
  /// shows the same lengths in the same notation and two copies of a suter
  /// calculation is one too many.
  String _lengthInchSutterDetailed(double ft) =>
      CutLength.fromFeet(ft).inFeetInchSuter;

  /// Picks the length format for the current report. Only inch.sutter
  /// fabrication runs get the detailed feet/inch/sutter form; estimation (feet
  /// or cm) keeps its existing decimal-feet display untouched.
  String _lengthDisplay(double ft) => (_report?.displayUnit == 'inch_sutter')
      ? _lengthInchSutterDetailed(ft)
      : _stockDisplayInFeet(ft);

  String _cutRowKey(
    String sectionName,
    int groupIndex,
    int cutIndex,
    CuttingReportCut cut,
  ) {
    return '$sectionName|$groupIndex|$cutIndex|${cut.label}|${cut.lengthFt}';
  }

  void _toggleMarkedCutRow(String rowKey) {
    setState(() {
      if (_markedCutRowKeys.contains(rowKey)) {
        _markedCutRowKeys.remove(rowKey);
      } else {
        _markedCutRowKeys.add(rowKey);
      }
    });
  }

  Widget _buildCutCell(String text, {required bool isMarked}) {
    return Stack(
      alignment: Alignment.centerLeft,
      children: <Widget>[
        Text(
          text,
          style: TextStyle(
            color: isMarked
                ? AppTheme.textPrimary.withValues(alpha: 0.82)
                : AppTheme.textPrimary,
            fontWeight: isMarked ? FontWeight.w900 : FontWeight.w700,
            fontSize: 13,
          ),
        ),
        if (isMarked)
          Positioned.fill(
            child: Align(
              alignment: Alignment.center,
              child: Container(
                height: 2,
                color: AppTheme.royalBlue.withValues(alpha: 0.95),
              ),
            ),
          ),
      ],
    );
  }

  Future<void> _downloadCuttingPdf() async {
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();

    try {
      final String fileName = await PdfDownloadWorkflow.generateAndDownload(
        endpoint: '/api/pdf/cutting',
        payload: <String, Object?>{'projectId': widget.projectId},
        generationFailureMessage: 'Unable to generate cutting PDF.',
      );
      messenger.showSnackBar(
        SnackBar(content: Text('PDF downloaded to Downloads: $fileName')),
      );
    } on PdfDownloadException catch (error) {
      messenger.showSnackBar(SnackBar(content: Text(error.message)));
    } catch (_) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Unable to reach PDF service.')),
      );
    }
  }

  Future<void> _shareCuttingPdf() async {
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();

    try {
      final String fileName = await PdfDownloadWorkflow.generateAndShare(
        endpoint: '/api/pdf/cutting',
        payload: <String, Object?>{'projectId': widget.projectId},
        generationFailureMessage: 'Unable to generate cutting PDF.',
      );
      messenger.showSnackBar(
        SnackBar(content: Text('Opening share sheet: $fileName')),
      );
    } on PdfDownloadException catch (error) {
      messenger.showSnackBar(SnackBar(content: Text(error.message)));
    } catch (_) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Unable to reach PDF service.')),
      );
    }
  }

  Future<void> _showShareOptions() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (BuildContext context) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              ListTile(
                leading: const Icon(Icons.download_rounded),
                title: const Text('PDF'),
                onTap: () async {
                  Navigator.of(context).pop();
                  await _downloadCuttingPdf();
                },
              ),
              ListTile(
                leading: const Icon(Icons.share_outlined),
                title: const Text('Share PDF'),
                onTap: () async {
                  Navigator.of(context).pop();
                  await _shareCuttingPdf();
                },
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _openRecalculationScreen() async {
    final CuttingReportSection? section = _selectedSection;
    final CuttingReport? report = _report;
    if (section == null || report == null) {
      return;
    }

    final CuttingReport? updatedReport = await Navigator.of(context)
        .push<CuttingReport>(
          MaterialPageRoute<CuttingReport>(
            builder: (BuildContext context) => SectionRecalculationScreen(
              section: section,
              projectId: widget.projectId,
              requestContext: widget.requestContext,
              displayUnit: report.displayUnit,
              repository: _repository,
            ),
          ),
        );

    if (!mounted || updatedReport == null) {
      return;
    }

    final bool containsSelectedSection = updatedReport.sections.any(
      (CuttingReportSection candidate) => candidate.key == section.key,
    );

    setState(() {
      _report = updatedReport;
      _selectedSectionKey = containsSelectedSection
          ? section.key
          : (updatedReport.sections.isEmpty
                ? null
                : updatedReport.sections.first.key);
      _markedCutRowKeys.clear();
    });
  }

  void _handleNextPressed() {
    if (!_canProceedToMaterialSelection) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Wait for optimization to finish before opening Material Selection.',
          ),
        ),
      );
      return;
    }

    // Straight to rates. Gauge and colour used to be asked here, once, for
    // everything that followed; they now belong to each window and were
    // answered while it was entered, so there is nothing left to ask.
    final WindowMaterial material = widget.session.representativeMaterial;
    final Widget nextScreen =
        widget.materialSelectionBuilder?.call(
          context,
          widget.projectId,
          widget.projectName,
          widget.projectLocation,
        ) ??
        RateReviewScreen(
          session: widget.session,
          gaugeLabel: material.gauge,
          gaugeValue: material.gauge,
          colorLabel: AluminiumColors.labelFor(material.color),
          colorValue: material.color,
          projectId: widget.projectId,
          projectName: widget.projectName,
          projectLocation: widget.projectLocation,
          requestContext: widget.requestContext,
        );
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        settings: RouteSettings(name: FlowSteps.rates.id),
        builder: (BuildContext context) => nextScreen,
      ),
    );
  }

  Widget? _buildBottomActions(BuildContext context) {
    if (_isLoading || _errorMessage != null || _report == null) {
      return null;
    }

    final bool canRecalculate = _canRecalculateSection;
    if (!widget.showPdfActions && !canRecalculate) {
      return null;
    }

    return BottomActionBar(
      children: <Widget>[
        if (widget.showPdfActions)
          Expanded(
            child: FilledButton.icon(
              onPressed: _downloadCuttingPdf,
              icon: const Icon(Icons.download_rounded),
              label: const Text('PDF'),
            ),
          ),
        if (widget.showPdfActions && canRecalculate)
          const SizedBox(width: AppTheme.space4),
        if (canRecalculate)
          Expanded(
            child: FilledButton.tonalIcon(
              onPressed: _openRecalculationScreen,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text(
                'Recalc',
                maxLines: 1,
                overflow: TextOverflow.visible,
                softWrap: false,
              ),
            ),
          ),
        if (widget.showPdfActions) ...<Widget>[
          const SizedBox(width: AppTheme.space4),
          IconButton.filledTonal(
            tooltip: 'Share',
            onPressed: _showShareOptions,
            icon: const Icon(Icons.share_outlined),
          ),
        ],
      ],
    );
  }

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ?? OptimizationRepository();
    final CuttingReport? ready = widget.initialReport;
    if (ready != null) {
      _show(ready);
    } else {
      _loadReport();
    }
  }

  /// [report] on screen, the first section picked and nothing marked cut.
  void _show(CuttingReport report) {
    _report = report;
    _isLoading = false;
    _selectedSectionKey = report.sections.isEmpty
        ? null
        : report.sections.first.key;
    _markedCutRowKeys.clear();
  }

  Future<void> _loadReport() async {
    _elapsedTimer?.cancel();
    final DateTime startedAt = DateTime.now();
    setState(() {
      _isLoading = true;
      _errorMessage = null;
      _progressPercent = 0;
      _elapsedSeconds = 0;
      _calculationStartedAt = startedAt;
    });
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !_isLoading || _calculationStartedAt == null) return;
      setState(() {
        _elapsedSeconds = DateTime.now().difference(_calculationStartedAt!).inSeconds;
      });
    });

    try {
      final CuttingReport report = await _repository.fetchLengthOptimization(
        widget.items,
        projectId: widget.projectId,
        context: widget.requestContext,
        projectName: widget.projectName,
        projectLocation: widget.projectLocation,
        onProgress: (OptimizationProgress progress) {
          if (!mounted) return;
          setState(() {
            _progressPercent = progress.percent;
            if (progress.elapsedSeconds > _elapsedSeconds) {
              _elapsedSeconds = progress.elapsedSeconds;
            }
          });
        },
      );
      if (!mounted) {
        return;
      }
      _elapsedTimer?.cancel();
      _elapsedTimer = null;
      setState(() => _show(report));
    } on Exception catch (error) {
      if (!mounted) {
        return;
      }
      _elapsedTimer?.cancel();
      _elapsedTimer = null;
      setState(() {
        _isLoading = false;
        _errorMessage = error.toString();
      });
    }
  }

  String get _elapsedLabel {
    final int minutes = _elapsedSeconds ~/ 60;
    final int seconds = _elapsedSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  @override
  void dispose() {
    _elapsedTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Length Optimization'),
        actions: <Widget>[
          NextStepAction(
            onPressed: _canProceedToMaterialSelection
                ? _handleNextPressed
                : null,
          ),
        ],
      ),
      bottomNavigationBar: FlowBottomBar(
        stepId: FlowSteps.lengthOptimization.id,
        actions: _buildBottomActions(context),
      ),
      body: AppScreenShell(child: _buildBody(context)),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_isLoading) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                'Calculating the cutting plan...',
                textAlign: TextAlign.center,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 16),
              LinearProgressIndicator(value: _progressPercent / 100),
              const SizedBox(height: 10),
              Text(
                '$_progressPercent%  •  Time: $_elapsedLabel',
                key: const Key('optimization_progress_label'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              const Text(
                'Large projects can take a few minutes. Please keep the app '
                'open until the result appears.',
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }

    if (_errorMessage != null) {
      // The message already names the cause and the screen to fix it on. A
      // fixed "check your units" tip used to be pasted under every failure,
      // which told someone with no signal, an expired session or a missing
      // rate to go and look at their window sizes.
      final (String title, String body) = OptimizationErrorText.split(
        _errorMessage!,
      );
      return Center(
        child: StateMessageCard(
          icon: Icons.auto_graph_rounded,
          title: title,
          message: body,
          iconColor: AppTheme.danger,
          action: FilledButton.icon(
            onPressed: _loadReport,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('Retry'),
          ),
        ),
      );
    }

    final CuttingReport? report = _report;
    if (report == null) {
      return const Center(
        child: StateMessageCard(
          icon: Icons.grid_off_rounded,
          title: 'No optimization data',
        ),
      );
    }

    if (report.sections.isEmpty) {
      return Center(
        child: StateMessageCard(
          icon: Icons.layers_clear_rounded,
          title: 'No optimization data',
          message: report.errors.isNotEmpty
              ? OptimizationErrorText.friendlyAll(report.errors).join('\n\n')
              : 'No optimization data.',
        ),
      );
    }

    final CuttingReportSection? section = _selectedSection;

    return ListView(
      children: <Widget>[
        AppHeroHeader(
          eyebrow: 'OPTIMIZATION',
          title: widget.requestContext == 'fabrication'
              ? 'Length Cutting Plan'
              : 'Length cutting layout',
          videoKey: widget.requestContext == 'fabrication'
              ? TutorialVideos.fabricationLengthOptimization
              : TutorialVideos.estimationLengthOptimization,
          subtitle:
              'Compare sections, inspect grouped lengths, and mark finished cuts while keeping recalculation one tap away.',
        ),
        const SizedBox(height: AppTheme.space5),
        ProjectMetaStrip(
          projectName: widget.projectName,
          projectLocation: widget.projectLocation,
          extras: <Widget>[
            _MetaChip(label: 'Windows', value: '${widget.items.length}'),
          ],
        ),
        const SizedBox(height: AppTheme.space6),
        SectionSurfaceCard(
          title: 'Sections',
          subtitle:
              'Choose the section to inspect. The active section stays visually highlighted.',
          child: Wrap(
            spacing: AppTheme.space3,
            runSpacing: AppTheme.space3,
            children: report.sections
                .map((CuttingReportSection item) {
                  final bool isSelected = item.key == section?.key;
                  return ChoiceChip(
                    // The stock under the name, because a job can list the
                    // same profile twice and the two piles are cut from
                    // different bars. Without it both chips read "DC30F".
                    label: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(item.name),
                        if (item.materialLabel.isNotEmpty)
                          Text(
                            item.materialLabel,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  fontWeight: FontWeight.w600,
                                  color: isSelected
                                      ? AppTheme.royalBlue
                                      : AppTheme.textSecondary,
                                ),
                          ),
                      ],
                    ),
                    selected: isSelected,
                    onSelected: (_) {
                      setState(() {
                        _selectedSectionKey = item.key;
                      });
                    },
                  );
                })
                .toList(growable: false),
          ),
        ),
        if (report.errors.isNotEmpty) ...<Widget>[
          const SizedBox(height: AppTheme.space5),
          StateMessageCard(
            icon: Icons.warning_amber_rounded,
            title: 'Check these',
            message: OptimizationErrorText.friendlyAll(
              report.errors,
            ).join('\n\n'),
            iconColor: AppTheme.warning,
          ),
        ],
        if (section != null) ...<Widget>[
          const SizedBox(height: AppTheme.space6),
          Row(
            children: <Widget>[
              Expanded(
                child: MetricCard(
                  label: 'Selected Section',
                  // Name and stock together: this card is what tells you which
                  // of two same-named piles you are looking at.
                  value: section.materialLabel.isEmpty
                      ? section.name
                      : '${section.name}\n${section.materialLabel}',
                  icon: Icons.straighten_rounded,
                ),
              ),
              if (section.summary != null) ...<Widget>[
                const SizedBox(width: AppTheme.space4),
                Expanded(
                  child: MetricCard(
                    label: 'Lengths',
                    value: '${section.groups.length}',
                    icon: Icons.segment_rounded,
                    accent: AppTheme.tealAccent,
                  ),
                ),
              ],
            ],
          ),
          if (section.summary != null) ...<Widget>[
            const SizedBox(height: AppTheme.space5),
            _buildSummaryCard(context, section.summary!),
          ],
          const SizedBox(height: AppTheme.space5),
          if (section.hasPairs) ...<Widget>[
            _buildPairCuttingNote(context, section.cutTogetherSizes),
            const SizedBox(height: AppTheme.space5),
          ],
          ...section.barBlocksLongestFirst.map(
            (CuttingReportBarBlock block) => Padding(
              padding: const EdgeInsets.only(bottom: AppTheme.space5),
              child: _buildGroupCard(
                context,
                section.name,
                block.index,
                block.bar,
                block: block,
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSummaryCard(BuildContext context, CuttingReportSummary summary) {
    final String usedLengths = summary.usedLengths.isEmpty
        ? '--'
        : summary.usedLengthsLongestFirst.map(_lengthDisplay).join(', ');
    return SectionSurfaceCard(
      title: 'Section Summary',
      child: Row(
        children: <Widget>[
          Expanded(
            child: MetricCard(
              label: 'Lengths',
              value: usedLengths,
              icon: Icons.format_list_bulleted_rounded,
            ),
          ),
          const SizedBox(width: AppTheme.space4),
          Expanded(
            child: MetricCard(
              label: 'Total Length',
              value: _lengthDisplay(summary.totalLength),
              icon: Icons.stacked_line_chart_rounded,
              accent: AppTheme.tealAccent,
            ),
          ),
        ],
      ),
    );
  }

  /// Says what the x 2 and x 4 cards are, once, above them.
  Widget _buildPairCuttingNote(BuildContext context, Set<int> sizes) {
    return Container(
      key: const Key('pair_cutting_note'),
      padding: const EdgeInsets.all(AppTheme.space4),
      decoration: BoxDecoration(
        color: AppTheme.violet.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(AppTheme.radiusMd),
        border: Border.all(color: AppTheme.violet.withValues(alpha: 0.25)),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.content_copy_rounded, color: AppTheme.violet, size: 20),
          const SizedBox(width: AppTheme.space3),
          Expanded(
            child: Text(
              sizes.contains(4)
                  ? (sizes.contains(2)
                      ? 'Cut together: each "x 2" card is two bars with the '
                          'same cuts, each "x 4" card four. Clamp the lengths '
                          'together and cut them at once.'
                      : 'Cut together: each "x 4" card is four bars with the '
                          'same cuts. Clamp the four lengths together and cut '
                          'them at once.')
                  : 'Pair cutting: each "x 2" card is two bars with the same '
                      'cuts. Clamp both lengths together and cut them at once.',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// One value when the bars cut together agree, each when they do not. For
  /// a pair: the first, or "first / second".
  static String _both(String first, Iterable<String> others) {
    final List<String> differing = <String>[];
    for (final String other in others) {
      if (other.isNotEmpty && other != first && !differing.contains(other)) {
        differing.add(other);
      }
    }
    return differing.isEmpty ? first : <String>[first, ...differing].join(' / ');
  }

  Widget _buildGroupCard(
    BuildContext context,
    String sectionName,
    int groupIndex,
    CuttingReportGroup group, {
    CuttingReportBarBlock? block,
  }) {
    // Bars cut together -- a pair, or M24's four -- are one card: lengths
    // clamped side by side and cut at once. The cuts are the same; only the
    // window a piece goes to can differ, and then each is named.
    final bool isPair = block?.isPair ?? false;
    final int together = block?.count ?? 1;
    final String wastageText =
        'Wastage: ${SuterHalf.inText(group.wastageDisplay)}'
        '${group.offcut ? ' | Offcut' : ''}';
    return SectionSurfaceCard(
      title: isPair
          ? 'Lengths: ${_lengthDisplay(group.stockLenFt)}  x $together — cut together'
          : 'Lengths: ${_lengthDisplay(group.stockLenFt)}',
      trailing: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: AppTheme.space4,
          vertical: AppTheme.space3,
        ),
        decoration: AppTheme.infoChipDecoration(emphasized: true),
        child: Text(
          wastageText,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: group.offcut ? AppTheme.warning : AppTheme.textPrimary,
            fontWeight: FontWeight.w900,
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // The bar drawn to scale, above the list that details it. Ticking a
          // cut below greys its block here, so what stays coloured is what is
          // still to be cut.
          CutLayoutBar(
            segments: group.cuts.asMap().entries.map((
              MapEntry<int, CuttingReportCut> entry,
            ) {
              final CuttingReportCut cut = entry.value;
              final List<int> otherWindows = <int>[
                for (final CuttingReportCut other
                    in block?.othersCutAt(entry.key) ?? const <CuttingReportCut>[])
                  if (other.windowNo != cut.windowNo) other.windowNo,
              ];
              final String windowNo =
                  <int>{cut.windowNo, ...otherWindows}.join('+');
              return CutLayoutSegment(
                label: '$windowNo/${_pieceSymbolForCut(cut)}',
                lengthFt: cut.lengthFt,
                isCut: _markedCutRowKeys.contains(
                  _cutRowKey(sectionName, groupIndex, entry.key, cut),
                ),
              );
            }).toList(growable: false),
            wastageFt: group.wastageFt,
            isOffcut: group.offcut,
            totalLabel: _lengthDisplay(group.stockLenFt),
          ),
          const SizedBox(height: AppTheme.space5),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: DataTable(
              showCheckboxColumn: false,
          columns: const <DataColumn>[
            // Cuts first: it is the number being worked to at the saw, and
            // it was the last column on a table that scrolls sideways. The
            // window size, which is background, moved to the far end.
            DataColumn(label: Text('Cuts')),
            DataColumn(label: Text('Dimension')),
            DataColumn(label: Text('Window No')),
            DataColumn(label: Text('Window')),
            DataColumn(label: Text('WinSize')),
          ],
          rows: group.cuts
              .asMap()
              .entries
              .map((MapEntry<int, CuttingReportCut> entry) {
                final int cutIndex = entry.key;
                final CuttingReportCut cut = entry.value;
                final List<CuttingReportCut> otherCuts =
                    block?.othersCutAt(cutIndex) ?? const <CuttingReportCut>[];
                final String rowKey = _cutRowKey(
                  sectionName,
                  groupIndex,
                  cutIndex,
                  cut,
                );
                final bool isMarked = _markedCutRowKeys.contains(rowKey);
                return DataRow(
                  selected: isMarked,
                  onSelectChanged: (_) => _toggleMarkedCutRow(rowKey),
                  cells: <DataCell>[
                    // Same order as the headers above, and kept next to them
                    // in the file for that reason: a cell list that drifts
                    // from its headers puts every number under the wrong
                    // name, and on a cutting sheet that gets metal cut wrong.
                    // The engine writes a half suter as .5; shown as ½.
                    DataCell(
                      _buildCutCell(
                        isPair
                            ? '${SuterHalf.inText(cut.lengthDisplay)}  x $together'
                            : SuterHalf.inText(cut.lengthDisplay),
                        isMarked: isMarked,
                      ),
                    ),
                    DataCell(
                      _buildCutCell(
                        _pieceSymbolForCut(cut),
                        isMarked: isMarked,
                      ),
                    ),
                    DataCell(
                      _buildCutCell(
                        _both(
                          cut.windowNo.toString(),
                          otherCuts.map((CuttingReportCut o) => o.windowNo.toString()),
                        ),
                        isMarked: isMarked,
                      ),
                    ),
                    DataCell(
                      _buildCutCell(
                        _both(
                          cut.windowName,
                          otherCuts.map((CuttingReportCut o) => o.windowName),
                        ),
                        isMarked: isMarked,
                      ),
                    ),
                    DataCell(
                      _buildCutCell(
                        _both(
                          _winSizeForCut(cut),
                          otherCuts.map(_winSizeForCut),
                        ),
                        isMarked: isMarked,
                      ),
                    ),
                  ],
                );
                  })
                  .toList(growable: false),
            ),
          ),
        ],
      ),
    );
  }
}

class _MetaChip extends StatelessWidget {
  final String label;
  final String value;

  const _MetaChip({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppTheme.space4,
        vertical: AppTheme.space3,
      ),
      decoration: AppTheme.infoChipDecoration(emphasized: true),
      child: Text(
        '$label: $value',
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          color: AppTheme.textPrimary,
          fontWeight: FontWeight.w800,
        ),
      ),
    );
  }
}
