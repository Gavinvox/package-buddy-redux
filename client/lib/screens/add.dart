// Add a package: number, description, carrier (auto-detect + searchable override), direction.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models.dart';
import '../state.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/scanner.dart';
import 'detail.dart' show outcomeText;

const _kTrackingQueryKeys = {
  'tlabels',
  'qtc_tlabels1',
  'tracknum',
  'tracknums',
  'trackingnumber',
  'tracking_number',
  'trknbr',
  'tracknumbers',
  'tracking-id',
  'trackingid',
  'origtracknum',
  'track',
  'id',
  'code',
};

/// Extract a plausible tracking number from shared text, URLs, or barcode scans.
String extractTrackingNumber(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return trimmed;
  // 1. Check any http(s) URLs for common carrier tracking query parameters first.
  for (final m in RegExp(r'https?://\S+', caseSensitive: false).allMatches(trimmed)) {
    final rawUrl = m.group(0)!.replaceAll(RegExp(r'[),.;!?\]>"]+$'), '');
    final uri = Uri.tryParse(rawUrl);
    if (uri == null) continue;
    for (final entry in uri.queryParameters.entries) {
      if (!_kTrackingQueryKeys.contains(entry.key.toLowerCase())) continue;
      final candidate = entry.value.trim().replaceAll(RegExp(r'[\s-]+'), '');
      if (RegExp(r'^(?=[A-Za-z0-9]*\d)[A-Za-z0-9]{8,40}$').hasMatch(candidate)) {
        return candidate;
      }
    }
  }
  // 2. Plain tracking number (must contain at least one digit).
  if (RegExp(r'^(?=[A-Za-z0-9]*\d)[A-Za-z0-9]{8,40}$').hasMatch(trimmed)) {
    return trimmed;
  }
  // 3. Scan freeform text for a 10–34 char alphanumeric token containing at least one digit.
  final m = RegExp(r'\b(?=[A-Z0-9]*\d)[A-Z0-9]{10,34}\b').firstMatch(trimmed.toUpperCase());
  return m?.group(0) ?? trimmed;
}

class AddScreen extends StatefulWidget {
  const AddScreen({super.key, this.initialNumber});
  final String? initialNumber;
  @override
  State<AddScreen> createState() => _AddScreenState();
}

class _AddScreenState extends State<AddScreen> {
  final _number = TextEditingController();
  final _desc = TextEditingController();
  String _direction = 'receiving';
  bool _track = true;
  Detection? _detected;
  Carrier? _override;
  Timer? _debounce;
  bool _saving = false;
  String? _clipboardSuggestion;

  @override
  void initState() {
    super.initState();
    final init = widget.initialNumber?.trim();
    if (init != null && init.isNotEmpty) {
      _number.text = _extractTrackingNumber(init);
      _numberChanged(_number.text);
    } else {
      _checkClipboard();
    }
  }

  static String _extractTrackingNumber(String raw) => extractTrackingNumber(raw);

  Future<void> _checkClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final raw = data?.text?.trim() ?? '';
      if (raw.isEmpty || raw.contains('://') || raw.contains('\n')) return;
      final clean = raw.replaceAll(RegExp(r'\s+'), '');
      if (RegExp(r'^[A-Za-z0-9]{8,40}$').hasMatch(clean) && RegExp(r'[0-9]').hasMatch(clean)) {
        if (mounted && _number.text.isEmpty) {
          setState(() => _clipboardSuggestion = clean);
        }
      }
    } catch (_) {}
  }

  Future<void> _pasteFromClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text?.trim() ?? '';
      if (text.isEmpty) {
        if (mounted) toast(context, 'Clipboard is empty');
        return;
      }
      final extracted = _extractTrackingNumber(text);
      setState(() {
        _number.text = extracted;
        _clipboardSuggestion = null;
      });
      _numberChanged(extracted);
    } catch (_) {}
  }

  Future<void> _scan() async {
    final code = await scanBarcode(context);
    if (code != null && code.isNotEmpty && mounted) {
      final extracted = _extractTrackingNumber(code);
      setState(() {
        _number.text = extracted;
        _clipboardSuggestion = null;
      });
      _numberChanged(extracted);
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _number.dispose();
    _desc.dispose();
    super.dispose();
  }

  void _numberChanged(String v) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 400), () async {
      final n = v.trim();
      if (n.length < 6) {
        setState(() => _detected = null);
        return;
      }
      try {
        final d = await app.api.detect(n);
        if (mounted && _number.text.trim() == n) setState(() => _detected = d);
      } catch (_) {}
    });
  }

  Future<void> _pickCarrier() async {
    final c = await showDialog<Carrier>(context: context, builder: (_) => const CarrierPicker());
    if (c != null) setState(() => _override = c);
  }

  Future<void> _save() async {
    final n = _number.text.trim();
    if (n.length < 3) {
      toast(context, 'Enter a tracking number');
      return;
    }
    setState(() => _saving = true);
    try {
      // Only a confident local match or the user's choice is sent; otherwise 17TRACK decides.
      final carrier = _override?.code ?? (_detected?.confident == true ? _detected!.code : null);
      final (p, outcome) = await app.api.addPackage(
          number: n, carrier: carrier, description: _desc.text.trim(), direction: _direction, track: _track);
      app.packagesChanged();
      if (!mounted) return;
      toast(context, outcomeText(outcome));
      Navigator.pop(context, p);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final carrierName = _override?.name ?? _detected?.name;
    final limited = _override?.limited ?? _detected?.limited ?? false;
    final band = carrierBand(_override?.code ?? _detected?.code, carrierName);
    return Scaffold(
      appBar: AppBar(title: const Text('Add package'), actions: [
        IconButton(
            tooltip: 'Save',
            onPressed: _saving ? null : _save,
            icon: _saving
                ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white))
                : const Icon(Icons.check, size: 30)),
      ]),
      body: Constrained(
        maxWidth: 640,
        child: ListView(padding: const EdgeInsets.all(16), children: [
          if (_clipboardSuggestion != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Card(
                margin: EdgeInsets.zero,
                child: ListTile(
                  dense: true,
                  leading: const Icon(Icons.content_paste),
                  title: Text('Paste $_clipboardSuggestion?'),
                  subtitle: const Text('Detected tracking number on clipboard'),
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    TextButton(
                      onPressed: () {
                        final v = _clipboardSuggestion!;
                        setState(() {
                          _number.text = v;
                          _clipboardSuggestion = null;
                        });
                        _numberChanged(v);
                      },
                      child: const Text('Paste'),
                    ),
                    IconButton(
                      tooltip: 'Dismiss',
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: () => setState(() => _clipboardSuggestion = null),
                    ),
                  ]),
                ),
              ),
            ),
          TextField(
            controller: _number,
            autofocus: widget.initialNumber == null,
            onChanged: _numberChanged,
            onSubmitted: (_) => _save(),
            style: const TextStyle(fontSize: 20, letterSpacing: 0.5),
            decoration: InputDecoration(
              labelText: 'Tracking number',
              prefixIcon: const Icon(Icons.qr_code_2),
              hintText: 'e.g. 1Z999AA10123456784',
              suffixIcon: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(tooltip: 'Paste', icon: const Icon(Icons.content_paste), onPressed: _pasteFromClipboard),
                if (barcodeScannerSupported)
                  IconButton(tooltip: 'Scan barcode or QR', icon: const Icon(Icons.qr_code_scanner), onPressed: _scan),
              ]),
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _desc,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(labelText: 'Description (optional)', prefixIcon: Icon(Icons.label_outline)),
          ),
          const SectionHeader('Carrier'),
          Card(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Container(height: 8, color: carrierName == null ? theme.dividerColor : band.bg),
              ListTile(
                title: Text(carrierName ?? 'Detect automatically'),
                subtitle: Text(_override != null
                    ? 'Chosen by you'
                    : _detected == null
                        ? 'Type the number; 17TRACK will work out the carrier if we can\'t'
                        : _detected!.confident
                            ? 'Detected from the number format'
                            : (_detected!.code == null
                                ? '17TRACK will detect it'
                                : 'Best guess only; 17TRACK will confirm it')),
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  if (_override != null)
                    IconButton(
                        tooltip: 'Back to auto-detect',
                        icon: const Icon(Icons.close),
                        onPressed: () => setState(() => _override = null)),
                  TextButton(onPressed: _pickCarrier, child: const Text('Change')),
                ]),
              ),
              if (limited)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Text(
                      'Note: 17TRACK has limited or no data for this carrier right now (carrier not available via 17TRACK). '
                      'You can still save it and open it on the carrier\'s site.',
                      style: TextStyle(color: stateColor('out_for_delivery', theme.brightness))),
                ),
            ]),
          ),
          const SectionHeader('Direction'),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'receiving', label: Text('Receiving'), icon: Icon(Icons.arrow_back)),
              ButtonSegment(value: 'sending', label: Text('Sending'), icon: Icon(Icons.arrow_forward)),
            ],
            selected: {_direction},
            onSelectionChanged: (s) => setState(() => _direction = s.first),
          ),
          const SizedBox(height: 12),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: _track,
            onChanged: (v) => setState(() => _track = v),
            title: const Text('Track it now'),
            subtitle: const Text('A number new to this server uses 1 of the shared 17TRACK quota. '
                'Turn off to just save it.'),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _saving ? null : _save,
            icon: const Icon(Icons.add),
            label: const Padding(padding: EdgeInsets.all(12), child: Text('Add package', style: TextStyle(fontSize: 16))),
          ),
        ]),
      ),
    );
  }
}

/// Searchable carrier list (featured carriers first, then all ~3,500 17TRACK carriers).
class CarrierPicker extends StatefulWidget {
  const CarrierPicker({super.key});
  @override
  State<CarrierPicker> createState() => _CarrierPickerState();
}

class _CarrierPickerState extends State<CarrierPicker> {
  List<Carrier> _items = [];
  Timer? _debounce;
  String _q = '';

  @override
  void initState() {
    super.initState();
    _search('');
  }

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  Future<void> _search(String q) async {
    _q = q;
    try {
      final r = await app.api.carriers(q);
      if (mounted && q == _q) setState(() => _items = r);
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 600),
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: TextField(
              autofocus: true,
              decoration: const InputDecoration(prefixIcon: Icon(Icons.search), labelText: 'Search carriers'),
              onChanged: (v) {
                _debounce?.cancel();
                _debounce = Timer(const Duration(milliseconds: 250), () => _search(v.trim()));
              },
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: _items.length,
              itemBuilder: (_, i) {
                final c = _items[i];
                final band = carrierBand(c.code, c.name);
                return ListTile(
                  leading: Container(width: 10, height: 36, color: band.bg),
                  title: Text(c.name),
                  subtitle: Text([
                    if (c.featured) 'Popular',
                    if (c.country != null && c.country != '0') c.country!,
                    if (c.limited) 'limited via 17TRACK',
                  ].join(' · ')),
                  onTap: () => Navigator.pop(context, c),
                );
              },
            ),
          ),
          Align(
              alignment: Alignment.centerRight,
              child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')))),
        ]),
      ),
    );
  }
}
