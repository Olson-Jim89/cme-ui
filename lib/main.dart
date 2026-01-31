import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pdf_text/pdf_text.dart' as pdf_text;
import 'package:pdfx/pdfx.dart' as pdfx;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart' as sync_pdf;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  runApp(const PdfPreviewApp());
}

class PdfPreviewApp extends StatelessWidget {
  const PdfPreviewApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'PDF Spreadsheet Previewer',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
        useMaterial3: true,
      ),
      home: const PdfPreviewHomePage(),
    );
  }
}

class PdfPreviewHomePage extends StatefulWidget {
  const PdfPreviewHomePage({super.key});

  @override
  State<PdfPreviewHomePage> createState() => _PdfPreviewHomePageState();
}

class _PdfPreviewHomePageState extends State<PdfPreviewHomePage> {
  static const List<String> _tableHeaderKeywords = <String>[
    'product',
    'qty',
    'quantity',
    'part',
    'part no',
    'part #',
    'part number',
    'description',
    'price',
    'unit',
    'amount',
    'total',
    'sku',
    'item',
    'cost',
  ];

  final TextEditingController _pageInputController = TextEditingController(text: '1');
  pdfx.PdfController? _pdfController;
  pdfx.PdfDocument? _pdfDocument;
  List<File> _pdfFiles = <File>[];
  List<PageContent> _pageContents = <PageContent>[];
  String? _selectedDirectory;
  String? _selectedPdfPath;
  bool _isDocumentLoading = false;
  bool _isExtracting = false;
  int _pageCount = 0;
  int _currentPage = 1;
  bool _isSpreadsheetLoading = false;
  int _spreadsheetUpdateToken = 0;
  int? _spreadsheetLoadedPage;
  List<String> _sheetHeader = <String>[];
  List<List<String>> _sheetRows = <List<String>>[];
  int _sheetColumnCount = 0;
  int _sheetVersion = 0;

  @override
  void initState() {
    super.initState();
    if (!kIsWeb) {
      unawaited(_restoreLastSession());
    }
  }

  @override
  void dispose() {
    _pageInputController.dispose();
    _pdfController?.dispose();
    final pdfDocument = _pdfDocument;
    if (pdfDocument != null) {
      unawaited(pdfDocument.close());
    }
    super.dispose();
  }

  Future<void> _pickDirectory() async {
    if (kIsWeb) {
      _showError('Directory access is not available on the web.');
      return;
    }
    final String? directoryPath = await FilePicker.platform.getDirectoryPath();
    if (directoryPath == null) {
      return;
    }
    await _loadDirectoryFromPath(directoryPath);
  }

  Future<void> _loadDirectoryFromPath(String directoryPath) async {
    final Directory directory = Directory(directoryPath);
    if (!await directory.exists()) {
      _showError('Selected directory is not accessible.');
      await _clearLastDirectory();
      return;
    }
    final List<File> pdfFiles = <File>[];
    await for (final FileSystemEntity entity in directory.list()) {
      if (entity is File && entity.path.toLowerCase().endsWith('.pdf')) {
        pdfFiles.add(entity);
      }
    }
    pdfFiles.sort((File a, File b) => p.basename(a.path).compareTo(p.basename(b.path)));
    if (!mounted) {
      return;
    }
    setState(() {
      _selectedDirectory = directoryPath;
      _pdfFiles = pdfFiles;
      if (pdfFiles.isEmpty) {
        _selectedPdfPath = null;
      }
      _spreadsheetLoadedPage = null;
      _isSpreadsheetLoading = false;
      _sheetRows = <List<String>>[];
      _sheetColumnCount = 0;
    });
    if (!kIsWeb) {
      unawaited(_saveLastDirectory(directoryPath));
    }
    if (pdfFiles.isEmpty) {
      await _disposeCurrentDocument();
      _showMessage('No PDF files found in the chosen folder.');
      return;
    }
    if (_selectedPdfPath == pdfFiles.first.path && _pdfController != null) {
      return;
    }
    await _loadPdfFromPath(pdfFiles.first.path);
  }

  Future<void> _loadPdfFromPath(String path) async {
    setState(() {
      _isDocumentLoading = true;
      _selectedPdfPath = path;
      _spreadsheetLoadedPage = null;
      _isSpreadsheetLoading = false;
      _sheetRows = <List<String>>[];
      _sheetColumnCount = 0;
    });
    await _disposeCurrentDocument();
    try {
      final Future<pdfx.PdfDocument> documentFuture = pdfx.PdfDocument.openFile(path);
      final pdfx.PdfDocument document = await documentFuture;
      final pdfx.PdfController controller = pdfx.PdfController(
        document: documentFuture,
        initialPage: 1,
      );
      if (!mounted) {
        await document.close();
        return;
      }
      setState(() {
        _pdfDocument = document;
        _pdfController = controller;
        _pageCount = document.pagesCount;
        _currentPage = 1;
        _pageInputController.text = '1';
        _pageContents = <PageContent>[];
      });
      await _extractPageContent(path, document.pagesCount);
    } catch (error) {
      _showError('Failed to open PDF: $error');
    } finally {
      if (mounted) {
        setState(() {
          _isDocumentLoading = false;
        });
      }
    }
  }

  Future<void> _extractPageContent(String path, int pageCount) async {
    setState(() {
      _isExtracting = true;
    });
    try {
      final List<PageContent> pages = _isDesktopPlatform
          ? await _extractWithSyncfusion(path)
          : await _extractWithPdfText(path, pageCount);
      if (!mounted) {
        return;
      }
      setState(() {
        _pageContents = pages;
        if (pages.isEmpty) {
          _spreadsheetLoadedPage = null;
        }
      });
      if (pages.isNotEmpty) {
        unawaited(_updateSpreadsheetForPage(_currentPage));
      }
    } catch (error) {
      _showError('Text extraction failed: $error');
    } finally {
      if (mounted) {
        setState(() {
          _isExtracting = false;
        });
      }
    }
  }

  Future<void> _exportMarkdownFiles() async {
    if (_selectedPdfPath == null || _pageContents.isEmpty) {
      _showError('Load a PDF before exporting Markdown.');
      return;
    }
    try {
      final Directory baseDir = await getApplicationDocumentsDirectory();
      final String exportFolder = p.join(
        baseDir.path,
        'pdf_exports',
        p.basenameWithoutExtension(_selectedPdfPath!),
        'markdown',
      );
      final Directory exportDir = Directory(exportFolder);
      if (!await exportDir.exists()) {
        await exportDir.create(recursive: true);
      }
      for (final PageContent page in _pageContents) {
        final String fileName = 'page_${page.pageNumber.toString().padLeft(4, '0')}.md';
        final File markdownFile = File(p.join(exportDir.path, fileName));
        await markdownFile.writeAsString(page.markdown);
      }
      _showMessage('Markdown files saved to ${exportDir.path}.');
    } catch (error) {
      _showError('Markdown export failed: $error');
    }
  }

  Future<void> _exportJson() async {
    if (_selectedPdfPath == null || _pageContents.isEmpty) {
      _showError('Load a PDF before exporting JSON.');
      return;
    }
    try {
      final Directory baseDir = await getApplicationDocumentsDirectory();
      final String exportFolder = p.join(
        baseDir.path,
        'pdf_exports',
        p.basenameWithoutExtension(_selectedPdfPath!),
      );
      final Directory exportDir = Directory(exportFolder);
      if (!await exportDir.exists()) {
        await exportDir.create(recursive: true);
      }
      final Map<String, Object?> payload = <String, Object?>{
        'filePath': _selectedPdfPath,
        'fileName': p.basename(_selectedPdfPath!),
        'generatedAt': DateTime.now().toIso8601String(),
        'pages': _pageContents
            .map((PageContent page) => <String, Object?>{
                  'pageNumber': page.pageNumber,
                  'markdown': page.markdown,
                  'rawText': page.rawText,
                })
            .toList(),
      };
      final String jsonPath = p.join(
        exportDir.path,
        '${p.basenameWithoutExtension(_selectedPdfPath!)}.json',
      );
      final File jsonFile = File(jsonPath);
      const JsonEncoder encoder = JsonEncoder.withIndent('  ');
      await jsonFile.writeAsString(encoder.convert(payload));
      _showMessage('JSON exported to ${jsonFile.path}.');
    } catch (error) {
      _showError('JSON export failed: $error');
    }
  }

  Future<void> _exportToDatabase() async {
    if (_selectedPdfPath == null || _pageContents.isEmpty) {
      _showError('Load a PDF before exporting to the database.');
      return;
    }
    try {
      final Directory baseDir = await getApplicationDocumentsDirectory();
      final String dbPath = p.join(baseDir.path, 'pdf_page_content.db');
      final Database db = await openDatabase(
        dbPath,
        version: 1,
        onCreate: (Database database, int version) async {
          await database.execute('''
            CREATE TABLE IF NOT EXISTS page_content (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              file_path TEXT,
              page_number INTEGER,
              markdown TEXT,
              raw_text TEXT
            )
          ''');
        },
      );
      await db.transaction((Transaction txn) async {
        await txn.delete(
          'page_content',
          where: 'file_path = ?',
          whereArgs: <Object?>[_selectedPdfPath],
        );
        for (final PageContent page in _pageContents) {
          await txn.insert('page_content', <String, Object?>{
            'file_path': _selectedPdfPath,
            'page_number': page.pageNumber,
            'markdown': page.markdown,
            'raw_text': page.rawText,
          });
        }
      });
      await db.close();
      _showMessage('Saved ${_pageContents.length} pages to the database.');
    } catch (error) {
      _showError('Database export failed: $error');
    }
  }

  void _goToPage(int page) {
    final pdfx.PdfController? controller = _pdfController;
    final int? controllerPages = controller?.pagesCount;
    if (controller == null || controllerPages == null) {
      return;
    }
    if (page < 1 || page > controllerPages) {
      _showError('Page $page is outside the range 1-$_pageCount.');
      return;
    }
    controller.jumpToPage(page);
    setState(() {
      _currentPage = page;
      _pageInputController.text = page.toString();
    });
    if (_pageContents.isNotEmpty) {
      unawaited(_updateSpreadsheetForPage(page));
    }
  }

  void _changePage(int delta) {
    final int? controllerPages = _pdfController?.pagesCount;
    if (controllerPages == null) {
      return;
    }
    final int target = _currentPage + delta;
    if (target < 1 || target > controllerPages) {
      return;
    }
    _goToPage(target);
  }

  String _pageToMarkdown(int pageNumber, String text) {
    if (text.isEmpty) {
      return '# Page $pageNumber\n\n_No text extracted._';
    }
    return '# Page $pageNumber\n\n$text';
  }

  void _showError(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: Colors.red.shade700),
    );
  }

  void _showMessage(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _updateSpreadsheetForPage(int pageNumber) async {
    if (!mounted || _pageContents.isEmpty) {
      return;
    }
    if (pageNumber < 1 || pageNumber > _pageContents.length) {
      return;
    }
    final PageContent page = _pageContents[pageNumber - 1];
    final int requestToken = ++_spreadsheetUpdateToken;
    setState(() {
      _isSpreadsheetLoading = true;
      _spreadsheetLoadedPage = null;
    });
    await Future<void>.delayed(Duration.zero);
    final _TableExtractionResult table = _extractTableRows(
      page.rawText.split(RegExp(r'\r?\n')),
    );
    if (!mounted || _spreadsheetUpdateToken != requestToken) {
      return;
    }
    if (table.rows.isEmpty) {
      setState(() {
        _isSpreadsheetLoading = false;
        _spreadsheetLoadedPage = null;
        _sheetHeader = <String>[];
        _sheetRows = <List<String>>[];
        _sheetColumnCount = 0;
        _sheetVersion++;
      });
      return;
    }
    setState(() {
      _isSpreadsheetLoading = false;
      _spreadsheetLoadedPage = pageNumber;
      _sheetHeader = List<String>.from(table.rows.first);
      _sheetRows = table.rows
          .skip(1)
          .map((List<String> row) => List<String>.from(row))
          .toList();
      _sheetColumnCount = table.columnCount;
      _sheetVersion++;
    });
  }

  _TableExtractionResult _extractTableRows(List<String> rawLines) {
    final List<String> trimmedLines = <String>[];
    final List<List<String>> parsedLines = <List<String>>[];
    for (final String line in rawLines) {
      final String trimmed = line.trim();
      trimmedLines.add(trimmed);
      parsedLines.add(_splitLineIntoCells(line));
    }

    int headerIndex = -1;
    int detectedColumns = 0;
    int bestSpan = 0;
    for (int i = 0; i < parsedLines.length; i++) {
      final List<String> cells = parsedLines[i];
      if (cells.length < 2) {
        continue;
      }
      int span = 1;
      int candidateColumns = cells.length;
      for (int j = i + 1; j < parsedLines.length; j++) {
        final String nextTrimmed = trimmedLines[j];
        if (nextTrimmed.isEmpty) {
          break;
        }
        final List<String> nextCells = parsedLines[j];
        if (nextCells.length < 2) {
          break;
        }
        if ((nextCells.length - candidateColumns).abs() > 1) {
          break;
        }
        candidateColumns = math.max(candidateColumns, nextCells.length);
        span++;
      }
      final bool looksHeader = _looksLikeTableHeader(cells);
      if (span > bestSpan && (span >= 3 || looksHeader)) {
        bestSpan = span;
        headerIndex = i;
        detectedColumns = candidateColumns;
      }
    }

    if (headerIndex == -1) {
      for (int i = 0; i < parsedLines.length; i++) {
        final List<String> cells = parsedLines[i];
        if (cells.isEmpty) {
          continue;
        }
        if (_looksLikeTableHeader(cells)) {
          headerIndex = i;
          detectedColumns = cells.length;
          break;
        }
      }
    }

    if (headerIndex == -1 || detectedColumns == 0) {
      return const _TableExtractionResult(<List<String>>[], 0);
    }

    final List<List<String>> rows = <List<String>>[];
    rows.add(_normalizeRow(parsedLines[headerIndex], detectedColumns));

    for (int i = headerIndex + 1; i < parsedLines.length; i++) {
      final String trimmedLine = trimmedLines[i];
      if (trimmedLine.isEmpty && rows.length > 1) {
        break;
      }
      final List<String> cells = parsedLines[i];
      if (cells.isEmpty) {
        continue;
      }
      if (_looksLikeTableHeader(cells) && rows.length > 1) {
        break;
      }
      if (cells.length == 1 && rows.isNotEmpty) {
        final int lastColumnIndex = detectedColumns > 0 ? detectedColumns - 1 : 0;
        final String merged = '${rows.last[lastColumnIndex]} ${cells.first}'.trim();
        rows.last[lastColumnIndex] = merged;
        continue;
      }
      if ((cells.length - detectedColumns).abs() > 1) {
        if (rows.length > 1) {
          break;
        }
        continue;
      }
      final List<String> normalized = _normalizeRow(cells, detectedColumns);
      if (!_looksLikeDataRow(normalized)) {
        continue;
      }
      rows.add(normalized);
    }

    if (rows.length <= 1) {
      return const _TableExtractionResult(<List<String>>[], 0);
    }

    return _TableExtractionResult(rows, detectedColumns);
  }

  bool _looksLikeTableHeader(List<String> cells) {
    if (cells.length < 2) {
      return false;
    }
    final String combined = cells.join(' ').toLowerCase();
    int matches = 0;
    for (final String keyword in _tableHeaderKeywords) {
      if (combined.contains(keyword)) {
        matches++;
      }
    }
    return matches >= 2;
  }

  bool _looksLikeDataRow(List<String> cells) {
    if (cells.length < 2) {
      return false;
    }
    final RegExp numberPattern = RegExp(r'[0-9]');
    final bool hasNumber = cells.any((String value) => numberPattern.hasMatch(value));
    final bool hasWord = cells.any((String value) => RegExp(r'[A-Za-z]').hasMatch(value));
    return hasNumber || hasWord;
  }

  List<String> _normalizeRow(List<String> source, int columnCount) {
    if (columnCount <= 0) {
      return <String>[];
    }
    if (source.length == columnCount) {
      return List<String>.from(source);
    }
    if (source.length < columnCount) {
      final List<String> adjusted = List<String>.from(source);
      adjusted.addAll(List<String>.filled(columnCount - source.length, ''));
      return adjusted;
    }
    final List<String> adjusted = List<String>.from(source.take(columnCount - 1));
    adjusted.add(source.sublist(columnCount - 1).join(' '));
    return adjusted;
  }

  List<String> _splitLineIntoCells(String line) {
    final String trimmed = line.trim();
    if (trimmed.isEmpty) {
      return const <String>[];
    }
    if (trimmed.contains('\t')) {
      return trimmed
          .split('\t')
          .map((String value) => value.trim())
          .where((String value) => value.isNotEmpty)
          .toList();
    }
    if (RegExp(r'\s{2,}').hasMatch(trimmed)) {
      return trimmed
          .split(RegExp(r'\s{2,}'))
          .map((String value) => value.trim())
          .where((String value) => value.isNotEmpty)
          .toList();
    }
    return <String>[trimmed];
  }

  String _columnLabel(int index) {
    int current = index;
    final StringBuffer buffer = StringBuffer();
    while (current >= 0) {
      buffer.writeCharCode(65 + (current % 26));
      current = (current ~/ 26) - 1;
    }
    return buffer.toString().split('').reversed.join();
  }

  bool get _isDesktopPlatform =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  Future<void> _restoreLastSession() async {
    final String? savedPath = await _readLastDirectory();
    if (savedPath == null) {
      return;
    }
    await _loadDirectoryFromPath(savedPath);
  }

  Future<void> _disposeCurrentDocument() async {
    final pdfx.PdfController? previousController = _pdfController;
    final pdfx.PdfDocument? previousDocument = _pdfDocument;
    _pdfController = null;
    _pdfDocument = null;
    previousController?.dispose();
    if (previousDocument != null) {
      await previousDocument.close();
    }
  }

  Future<void> _saveLastDirectory(String path) async {
    try {
      final Directory baseDir = await getApplicationSupportDirectory();
      final File cacheFile = File(p.join(baseDir.path, 'last_directory.txt'));
      if (!await cacheFile.parent.exists()) {
        await cacheFile.parent.create(recursive: true);
      }
      await cacheFile.writeAsString(path);
    } catch (error, stackTrace) {
      debugPrint('Failed to persist directory: $error\n$stackTrace');
    }
  }

  Future<String?> _readLastDirectory() async {
    try {
      final Directory baseDir = await getApplicationSupportDirectory();
      final File cacheFile = File(p.join(baseDir.path, 'last_directory.txt'));
      if (!await cacheFile.exists()) {
        return null;
      }
      final String contents = (await cacheFile.readAsString()).trim();
      if (contents.isEmpty) {
        return null;
      }
      return contents;
    } catch (error, stackTrace) {
      debugPrint('Failed to read saved directory: $error\n$stackTrace');
      return null;
    }
  }

  Future<void> _clearLastDirectory() async {
    try {
      final Directory baseDir = await getApplicationSupportDirectory();
      final File cacheFile = File(p.join(baseDir.path, 'last_directory.txt'));
      if (await cacheFile.exists()) {
        await cacheFile.delete();
      }
    } catch (error, stackTrace) {
      debugPrint('Failed to clear saved directory: $error\n$stackTrace');
    }
  }

  Future<List<PageContent>> _extractWithPdfText(String path, int pageCount) async {
    final pdf_text.PDFDoc textDocument = await pdf_text.PDFDoc.fromPath(path);
    final int totalPages = math.min(pageCount, textDocument.length);
    final List<PageContent> pages = <PageContent>[];
    for (int pageNumber = 1; pageNumber <= totalPages; pageNumber++) {
      final pdf_text.PDFPage page = textDocument.pageAt(pageNumber);
      final String rawText = await page.text;
      pages.add(PageContent(
        pageNumber: pageNumber,
        rawText: rawText.trim(),
        markdown: _pageToMarkdown(pageNumber, rawText.trim()),
      ));
    }
    return pages;
  }

  Future<List<PageContent>> _extractWithSyncfusion(String path) async {
    final File file = File(path);
    final List<int> bytes = await file.readAsBytes();
    final sync_pdf.PdfDocument document = sync_pdf.PdfDocument(inputBytes: bytes);
    final sync_pdf.PdfTextExtractor extractor = sync_pdf.PdfTextExtractor(document);
    final int totalPages = document.pages.count;
    final List<PageContent> pages = <PageContent>[];
    for (int index = 0; index < totalPages; index++) {
      final String rawText = extractor.extractText(
        startPageIndex: index,
        endPageIndex: index,
      );
      final int pageNumber = index + 1;
      pages.add(PageContent(
        pageNumber: pageNumber,
        rawText: rawText.trim(),
        markdown: _pageToMarkdown(pageNumber, rawText.trim()),
      ));
    }
    document.dispose();
    return pages;
  }

  @override
  Widget build(BuildContext context) {
    final bool hasDocument = _pdfController != null && _pdfDocument != null;
    final bool isBusy = _isDocumentLoading || _isExtracting;
    return Scaffold(
      appBar: AppBar(
        title: const Text('PDF Spreadsheet Previewer'),
        actions: <Widget>[
          IconButton(
            tooltip: 'Choose Folder',
            onPressed: _pickDirectory,
            icon: const Icon(Icons.folder_open),
          ),
          IconButton(
            tooltip: 'Export Markdown Files',
            onPressed: hasDocument && !isBusy ? _exportMarkdownFiles : null,
            icon: const Icon(Icons.description_outlined),
          ),
          IconButton(
            tooltip: 'Export JSON',
            onPressed: hasDocument && !isBusy ? _exportJson : null,
            icon: const Icon(Icons.data_object),
          ),
          IconButton(
            tooltip: 'Export to Database',
            onPressed: hasDocument && !isBusy ? _exportToDatabase : null,
            icon: const Icon(Icons.table_rows_outlined),
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    FilledButton.tonalIcon(
                      onPressed: _pickDirectory,
                      icon: const Icon(Icons.folder),
                      label: Text(_selectedDirectory == null
                          ? 'Select PDF Folder'
                          : p.basename(_selectedDirectory!)),
                    ),
                    if (_pdfFiles.isNotEmpty)
                      SizedBox(
                        width: 220,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            const Padding(
                              padding: EdgeInsets.only(bottom: 4),
                              child: Text('PDF File', style: TextStyle(fontSize: 12)),
                            ),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: DropdownButtonHideUnderline(
                                child: DropdownButton<String>(
                                  value: _selectedPdfPath,
                                  isExpanded: true,
                                  items: _pdfFiles
                                      .map(
                                        (File file) => DropdownMenuItem<String>(
                                          value: file.path,
                                          child: Text(
                                            p.basename(file.path),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                      )
                                      .toList(),
                                  onChanged: (String? value) {
                                    if (value != null && value != _selectedPdfPath) {
                                      unawaited(_loadPdfFromPath(value));
                                    }
                                  },
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (hasDocument)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          IconButton(
                            tooltip: 'Previous Page',
                            onPressed: (_currentPage > 1 && !isBusy)
                                ? () => _changePage(-1)
                                : null,
                            icon: const Icon(Icons.chevron_left),
                          ),
                          SizedBox(
                            width: 72,
                            child: TextField(
                              controller: _pageInputController,
                              enabled: !isBusy,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                labelText: 'Page',
                                isDense: true,
                              ),
                              onSubmitted: (String value) {
                                final int? page = int.tryParse(value);
                                if (page != null) {
                                  _goToPage(page);
                                }
                              },
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Text('/ $_pageCount'),
                          ),
                          IconButton(
                            tooltip: 'Next Page',
                            onPressed: (_currentPage < _pageCount && !isBusy)
                                ? () => _changePage(1)
                                : null,
                            icon: const Icon(Icons.chevron_right),
                          ),
                        ],
                      ),
                  ],
                ),
                if (_selectedPdfPath != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      _selectedPdfPath!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Container(
                    color: Colors.black12,
                    child: _buildPdfView(hasDocument, isBusy),
                  ),
                ),
                const VerticalDivider(width: 1),
                Expanded(
                  child: Container(
                    color: Colors.white,
                    child: _buildSpreadsheetView(hasDocument),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPdfView(bool hasDocument, bool isBusy) {
    if (!hasDocument) {
      return const Center(
        child: Text('Select a folder and choose a PDF to begin.'),
      );
    }
    if (isBusy) {
      return const Center(child: CircularProgressIndicator());
    }
    return pdfx.PdfView(
      controller: _pdfController!,
      onPageChanged: (int page) {
        if (!mounted) {
          return;
        }
        setState(() {
          _currentPage = page;
          _pageInputController.text = page.toString();
        });
        if (_pageContents.isNotEmpty) {
          unawaited(_updateSpreadsheetForPage(page));
        }
      },
    );
  }

  Widget _buildSpreadsheetView(bool hasDocument) {
    if (!hasDocument) {
      return const Center(
        child: Text('Spreadsheet preview will appear here once a PDF is loaded.'),
      );
    }
    if (_isExtracting || _isSpreadsheetLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_pageContents.isEmpty || _sheetHeader.isEmpty) {
      return const Center(
        child: Text('No tabular data detected on this page.'),
      );
    }
    if (_spreadsheetLoadedPage == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final List<DataColumn> columns = <DataColumn>[
      const DataColumn(label: Center(child: Text('#'))),
      for (int columnIndex = 0; columnIndex < _sheetColumnCount; columnIndex++)
        DataColumn(
          label: Center(
            child: Text(
              columnIndex < _sheetHeader.length && _sheetHeader[columnIndex].isNotEmpty
                  ? _sheetHeader[columnIndex]
                  : _columnLabel(columnIndex),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
    ];

    final List<DataRow> rows = <DataRow>[];
    for (int rowIndex = 0; rowIndex < _sheetRows.length; rowIndex++) {
      rows.add(
        DataRow(
          cells: <DataCell>[
            DataCell(
              Center(
                child: Text(
                  '${rowIndex + 1}',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
            ),
            for (int columnIndex = 0; columnIndex < _sheetColumnCount; columnIndex++)
              DataCell(_buildEditableCell(rowIndex, columnIndex)),
          ],
        ),
      );
    }

    return SingleChildScrollView(
      scrollDirection: Axis.vertical,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: DataTable(
          columns: columns,
          rows: rows,
          headingRowHeight: 32,
          dataRowMinHeight: 20,
          dataRowMaxHeight: 160,
          columnSpacing: 6,
          dividerThickness: 0.6,
        ),
      ),
    );
  }

  Widget _buildEditableCell(int rowIndex, int columnIndex) {
    final List<String> row = _sheetRows[rowIndex];
    final String value = columnIndex < row.length ? row[columnIndex] : '';
    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 120, maxWidth: 320),
      child: TextFormField(
        key: ValueKey<String>('cell_${_sheetVersion}_${rowIndex}_${columnIndex}'),
        initialValue: value,
        decoration: const InputDecoration(
          isDense: true,
          contentPadding: EdgeInsets.all(5),
          border: OutlineInputBorder(gapPadding: 0.0),
        ),
        minLines: 1,
        maxLines: 4,
        onChanged: (String newValue) {
          setState(() {
            final List<String> targetRow = _sheetRows[rowIndex];
            if (targetRow.length <= columnIndex) {
              targetRow.addAll(List<String>.filled(columnIndex - targetRow.length + 1, ''));
            }
            targetRow[columnIndex] = newValue;
          });
        },
      ),
    );
  }
}

class PageContent {
  const PageContent({required this.pageNumber, required this.rawText, required this.markdown});

  final int pageNumber;
  final String rawText;
  final String markdown;
}

class _TableExtractionResult {
  const _TableExtractionResult(this.rows, this.columnCount);

  final List<List<String>> rows;
  final int columnCount;
}
