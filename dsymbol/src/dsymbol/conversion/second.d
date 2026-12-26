/**
 * This file is part of DCD, a development tool for the D programming language.
 * Copyright (C) 2014 Brian Schott
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 */

module dsymbol.conversion.second;

import dsymbol.semantic;
import dsymbol.string_interning;
import dsymbol.symbol;
import dsymbol.scope_;
import dsymbol.builtin.names;
import dsymbol.builtin.symbols;
import dsymbol.type_lookup;
import dsymbol.deferred;
import dsymbol.import_;
import dsymbol.modulecache;
import std.experimental.allocator;
import std.experimental.allocator.gc_allocator : GCAllocator;
import std.experimental.logger;
import dparse.ast;
import dparse.lexer;
import std.algorithm : filter;
import std.range;

void secondPass(SemanticSymbol* currentSymbol, Scope* moduleScope, ref ModuleCache cache)
{
	with (CompletionKind) final switch (currentSymbol.acSymbol.kind)
	{
	case className:
	case interfaceName:
		resolveInheritance(currentSymbol.acSymbol, currentSymbol.typeLookups,
			moduleScope, cache);
		break;
	case withSymbol:
	case variableName:
	case memberVariableName:
	case functionName:
	case ufcsName:
	case aliasName:
		// type may not be null in the case of a renamed import
		if (currentSymbol.acSymbol.type is null)
		{
			resolveType(currentSymbol.acSymbol, currentSymbol.typeLookups,
				moduleScope, cache);
		}
		break;
	case importSymbol:
		if (currentSymbol.acSymbol.type is null)
			resolveImport(currentSymbol.acSymbol, currentSymbol.typeLookups, cache);
		break;
	case variadicTmpParam:
		currentSymbol.acSymbol.type = variadicTmpParamSymbol;
		break;
	case typeTmpParam:
		currentSymbol.acSymbol.type = typeTmpParamSymbol;
		break;
	case structName:
	case unionName:
	case enumName:
	case keyword:
	case enumMember:
	case packageName:
	case moduleName:
	case dummy:
	case templateName:
	case mixinTemplateName:
		break;
	}

	foreach (child; currentSymbol.children)
		secondPass(child, moduleScope, cache);

	// Alias this and mixin templates are resolved after child nodes are
	// resolved so that the correct symbol information will be available.
	with (CompletionKind) switch (currentSymbol.acSymbol.kind)
	{
	case className:
	case interfaceName:
	case structName:
	case unionName:
		resolveAliasThis(currentSymbol.acSymbol, currentSymbol.typeLookups, moduleScope, cache);
		resolveMixinTemplates(currentSymbol.acSymbol, currentSymbol.typeLookups,
			moduleScope, cache);
		break;
	default:
		break;
	}
}

void resolveImport(DSymbol* acSymbol, ref TypeLookups typeLookups,
	ref ModuleCache cache)
in
{
	assert(acSymbol.kind == CompletionKind.importSymbol);
	assert(acSymbol.symbolFile !is null);
}
do
{
	DSymbol* moduleSymbol = cache.cacheModule(acSymbol.symbolFile);
	if (acSymbol.qualifier == SymbolQualifier.selectiveImport)
	{
		if (moduleSymbol is null)
		{
		tryAgain:
			DeferredSymbol* deferred = DeferredSymbolsAllocator.instance.make!DeferredSymbol(acSymbol);
			deferred.typeLookups.insert(typeLookups[]);
			// Get rid of the old references to the lookups, this new deferred
			// symbol owns them now
			typeLookups.clear();
			cache.deferredSymbols.insert(deferred);
		}
		else
		{
			immutable size_t breadcrumbCount = typeLookups.front.breadcrumbs.length;
			assert(breadcrumbCount <= 2 && breadcrumbCount > 0, "Malformed selective import");

			istring symbolName = typeLookups.front.breadcrumbs.front;
			DSymbol* selected = moduleSymbol.getFirstPartNamed(symbolName);
			if (selected is null)
				goto tryAgain;
			acSymbol.type = selected;
			acSymbol.ownType = false;

			// count of 1 means selective import
			// count of 2 means a renamed selective import
			if (breadcrumbCount == 2)
			{
				acSymbol.kind = CompletionKind.aliasName;
				acSymbol.symbolFile = acSymbol.altFile;
			}
		}
	}
	else
	{
		if (moduleSymbol is null)
		{
			DeferredSymbol* deferred = DeferredSymbolsAllocator.instance.make!DeferredSymbol(
				acSymbol);
			cache.deferredSymbols.insert(deferred);
		}
		else
		{
			acSymbol.type = moduleSymbol;
			acSymbol.ownType = false;
		}
	}
}

void resolveTypeFromType(DSymbol* symbol, TypeLookup* lookup, Scope* moduleScope,
	ref ModuleCache cache, Imports* imports)
in
{
	if (imports !is null)
		foreach (i; imports.opSlice())
			assert(i.kind == CompletionKind.importSymbol);
}
do
{
	// The left-most suffix
	DSymbol* suffix;
	// The right-most suffix
	DSymbol* lastSuffix;

	// Create symbols for the type suffixes such as array and
	// associative array
	while (!lookup.breadcrumbs.empty)
	{
		auto back = lookup.breadcrumbs.back;
		SymbolQualifier qualifier;
		if (back == ARRAY_SYMBOL_NAME) qualifier = SymbolQualifier.array;
		else if (back == ASSOC_ARRAY_SYMBOL_NAME) qualifier = SymbolQualifier.assocArray;
		else if (back == FUNCTION_SYMBOL_NAME) qualifier = SymbolQualifier.func;
		else if (back == POINTER_SYMBOL_NAME) qualifier = SymbolQualifier.pointer;
		else break;

		lastSuffix = GCAllocator.instance.make!DSymbol(back, CompletionKind.dummy, lastSuffix);
		lastSuffix.qualifier = qualifier;
		lastSuffix.ownType = true;

		final switch (qualifier)
		{
		case SymbolQualifier.none:
		case SymbolQualifier.selectiveImport:
			assert(false, "this should never be generated");
		case SymbolQualifier.func:
			lookup.breadcrumbs.popBack();
			lastSuffix.callTip = lookup.breadcrumbs.back();
			break;
		case SymbolQualifier.array: lastSuffix.addChildren(arraySymbols[], false); break;
		case SymbolQualifier.assocArray: lastSuffix.addChildren(assocArraySymbols[], false); break;
		case SymbolQualifier.pointer: lastSuffix.addChildren(pointerSymbols[], false); break;
		case SymbolQualifier.templated: lastSuffix.addChildren(templatedSymbols[], false); break;
		}

		if (suffix is null)
			suffix = lastSuffix;
		lookup.breadcrumbs.popBack();
	}

	Imports remainingImports;

	DSymbol* currentSymbol;

	void getSymbolFromImports(Imports* importList, istring name)
	{
		foreach (im; importList.opSlice())
		{
			assert(im.symbolFile !is null);
			// Try to find a cached version of the module
			DSymbol* moduleSymbol = cache.getModuleSymbol(im.symbolFile);
			// If the module has not been cached yet, store it in the
			// remaining imports list
			if (moduleSymbol is null)
			{
				remainingImports.insert(im);
				continue;
			}
			// Try to get the symbol from the imported module
			currentSymbol = moduleSymbol.getFirstPartNamed(name);
			if (currentSymbol is null)
				continue;
		}
	}

	// Follow all the names and try to resolve them
	bool first = true;
	auto breadcrumbs = lookup.breadcrumbs[];

	while (!breadcrumbs.empty)
	{
		auto part = breadcrumbs.front;
		breadcrumbs.popFront();
		scope (exit)
			first = false;

		if (part == TYPEOF_SYMBOL_NAME)
		{
			if (currentSymbol !is null)
			{
				warning("Invalid breadcrumbs, found `Type.typeof(...)`");
				return;
			}
			resolveTypeFromInitializer(symbol, lookup, moduleScope, cache,
				breadcrumbs, currentSymbol);
		}
		else if (first)
		{
			if (moduleScope is null)
				getSymbolFromImports(imports, part);
			else
			{
				auto symbols = part == MODULE_SYMBOL_NAME
					? {
						assert(!breadcrumbs.empty);
						part = breadcrumbs.front;
						breadcrumbs.popFront();
						return moduleScope.getSymbolsByName(part);
					}()
					: moduleScope.getSymbolsByNameAndCursor(part, symbol.location);
				if (symbols.length > 0)
					currentSymbol = symbols[0];
				else
				{
					// store the part, that'll be useful to resolve the type later
					symbol.typeSymbolName = istring(part);
					return;
				}
			}
		}
		else
		{
			if (currentSymbol.kind == CompletionKind.aliasName)
			{
				// Propagate the alias's instantiation identity (a direct
				// reference on the symbol itself wins).
				if (symbol.templateArgs is null
					&& currentSymbol.templateArgs !is null)
					symbol.templateArgs = currentSymbol.templateArgs;
				currentSymbol = currentSymbol.type;
			}
			if (currentSymbol is null)
				return;
			if (currentSymbol.kind == CompletionKind.moduleName && currentSymbol.type !is null)
				currentSymbol = currentSymbol.type;
			if (currentSymbol is null)
				return;
			if (currentSymbol.kind == CompletionKind.importSymbol)
				currentSymbol = currentSymbol.type;
			if (currentSymbol is null)
				return;
			currentSymbol = currentSymbol.getFirstPartNamed(part);
		}
		if (currentSymbol is null)
			return;
	}

	if (lastSuffix !is null)
	{
		assert(suffix !is null);
		suffix.type = currentSymbol;
		suffix.ownType = false;
		symbol.type = lastSuffix;
		symbol.ownType = true;
		if (currentSymbol is null && !remainingImports.empty)
		{
			//			info("Deferring type resolution for ", symbol.name);
			auto deferred = DeferredSymbolsAllocator.instance.make!DeferredSymbol(suffix);
			// TODO: The scope has ownership of the import information
			deferred.imports.insert(remainingImports[]);
			deferred.typeLookups.insert(lookup);
			cache.deferredSymbols.insert(deferred);
		}
	}
	else if (currentSymbol !is null)
	{
		symbol.type = currentSymbol;
		symbol.ownType = false;
		// Same propagation for a bare alias type (no further breadcrumb).
		if (symbol.templateArgs is null
			&& currentSymbol.kind == CompletionKind.aliasName
			&& currentSymbol.templateArgs !is null)
			symbol.templateArgs = currentSymbol.templateArgs;
	}
	else if (!remainingImports.empty)
	{
		auto deferred = DeferredSymbolsAllocator.instance.make!DeferredSymbol(symbol);
		//		info("Deferring type resolution for ", symbol.name);
		// TODO: The scope has ownership of the import information
		deferred.imports.insert(remainingImports[]);
		deferred.typeLookups.insert(lookup);
		cache.deferredSymbols.insert(deferred);
	}
}

private void resolveTypeFromInitializer(R)(DSymbol* symbol, TypeLookup* lookup,
	Scope* moduleScope, ref ModuleCache cache,
	ref R breadcrumbs, ref DSymbol* currentSymbol)
{
	if (breadcrumbs.empty)
		return;

	bool first = true;
	while (!breadcrumbs.empty)
	{
		auto crumb = breadcrumbs.front;
		breadcrumbs.popFront();
		if (crumb == TYPEOF_SYMBOL_NAME)
		{
			resolveTypeFromInitializer(symbol, lookup, moduleScope, cache,
				breadcrumbs, currentSymbol);
			if (currentSymbol is null)
				return;
			continue;
		}
		if (crumb == TYPEOF_END_SYMBOL_NAME)
			break;

		if (first)
		{
			first = false;
			currentSymbol = moduleScope.getFirstSymbolByNameAndCursor(
				symbolNameToTypeName(crumb), symbol.location);

			if (currentSymbol is null)
				return;
		}
		else if (crumb == ARRAY_LITERAL_SYMBOL_NAME)
		{
			auto arr = GCAllocator.instance.make!(DSymbol)(ARRAY_LITERAL_SYMBOL_NAME, CompletionKind.dummy, currentSymbol);
			arr.qualifier = SymbolQualifier.array;
			currentSymbol = arr;
		}
		else if (crumb == ARRAY_SYMBOL_NAME)
		{
			typeSwap(currentSymbol);
			if (currentSymbol is null)
				return;

			// Index expressions can be on a pointer, an array or an AA
			if (currentSymbol.qualifier == SymbolQualifier.array
				|| currentSymbol.qualifier == SymbolQualifier.assocArray
				|| currentSymbol.qualifier == SymbolQualifier.pointer
				|| currentSymbol.kind == CompletionKind.aliasName)
			{
				// may become null, returns later
				currentSymbol = currentSymbol.type;
			}
			else
			{
				auto opIndex = currentSymbol.getFirstPartNamed(internString("opIndex"));
				if (opIndex !is null)
				{
					currentSymbol = opIndex.type;
				}
				else
				{
					currentSymbol = null;
					return;
				}
			}
		}
		else if (crumb == "foreach")
		{
			typeSwap(currentSymbol);
			if (currentSymbol is null)
				return;
			// A function call aggregate (`foreach (x; getItems())`): the
			// function symbol's type IS its return type.
			if (currentSymbol.qualifier == SymbolQualifier.func
				|| currentSymbol.kind == CompletionKind.functionName)
			{
				if (currentSymbol.type is null || currentSymbol.type is currentSymbol)
					return;
				currentSymbol = currentSymbol.type;
			}
			if (currentSymbol.qualifier == SymbolQualifier.array
				|| currentSymbol.qualifier == SymbolQualifier.assocArray)
			{
				currentSymbol = currentSymbol.type;
				continue;
			}
			auto front = currentSymbol.getFirstPartNamed(internString("front"));
			if (front !is null)
			{
				currentSymbol = front.type;
				continue;
			}
			auto opApply = currentSymbol.getFirstPartNamed(internString("opApply"));
			if (opApply !is null)
			{
				currentSymbol = opApply.type;
				continue;
			}
		}
		else if (crumb == "foreachKey")
		{
			// The key/index variable of `foreach (k, v; aggregate)`: the
			// array index is size_t. The AA key type is not recorded
			// anywhere (addTypeToLookups drops the key of a type suffix),
			// so AA keys stay unresolved rather than guessed.
			typeSwap(currentSymbol);
			if (currentSymbol is null)
				return;
			if (currentSymbol.qualifier == SymbolQualifier.assocArray)
				return;
			currentSymbol = moduleScope.getFirstSymbolByNameAndCursor(
				getBuiltinTypeName(tok!"ulong"), symbol.location);
			if (currentSymbol is null)
				return;
			continue;
		}
		else
		{
			// Propagate the alias's instantiation identity (see
			// resolveTypeFromType).
			if (currentSymbol !is null
				&& currentSymbol.kind == CompletionKind.aliasName
				&& symbol.templateArgs is null
				&& currentSymbol.templateArgs !is null)
				symbol.templateArgs = currentSymbol.templateArgs;
			typeSwap(currentSymbol);
			if (currentSymbol is null)
				return;
			// A builtin property of the type resolved so far
			// (`auto x = Foo.init`): the shared property symbol carries
			// no type, so the walk would dead-end. `init` yields the
			// type itself; the others have builtin result types.
			if (crumb == "init")
			{
				continue;
			}
			else if (crumb == "sizeof" || crumb == "alignof")
			{
				currentSymbol = moduleScope.getFirstSymbolByNameAndCursor(
					getBuiltinTypeName(tok!"ulong"), symbol.location);
				if (currentSymbol is null)
					return;
				continue;
			}
			else if (crumb == "stringof" || crumb == "mangleof")
			{
				currentSymbol = moduleScope.getFirstSymbolByNameAndCursor(
					istring("string"), symbol.location);
				if (currentSymbol is null)
					return;
				continue;
			}
			else if (crumb == "tupleof")
			{
				// No sensible single type for the field tuple.
				return;
			}
			currentSymbol = currentSymbol.getFirstPartNamed(crumb);
		}
		if (currentSymbol is null)
			return;
	}
	// Same propagation for a bare alias initializer (`auto b = Foo;`).
	if (currentSymbol !is null
		&& currentSymbol.kind == CompletionKind.aliasName
		&& symbol.templateArgs is null
		&& currentSymbol.templateArgs !is null)
		symbol.templateArgs = currentSymbol.templateArgs;
	typeSwap(currentSymbol);
}

private:

void resolveInheritance(DSymbol* symbol, ref TypeLookups typeLookups,
	Scope* moduleScope, ref ModuleCache cache)
{
	outer: foreach (TypeLookup* lookup; typeLookups[])
	{
		if (lookup.kind != TypeLookupKind.inherit)
			continue;
		DSymbol* baseClass;
		assert(lookup.breadcrumbs.length > 0);

		auto symbolScope = moduleScope.getScopeByCursor(
			symbol.location + symbol.name.length);
		auto symbols = moduleScope.getSymbolsByNameAndCursor(lookup.breadcrumbs.front,
			symbol.location);
		if (symbols.length == 0)
		{
			deferInheritance(symbol, lookup, moduleScope.getScopeByCursor(symbol.location),
				cache);
			continue;
		}

		baseClass = symbols[0];
		lookup.breadcrumbs.popFront();
		foreach (part; lookup.breadcrumbs[])
		{
			symbols = baseClass.getPartsByName(part);
			if (symbols.length == 0)
				continue outer;
			baseClass = symbols[0];
		}

		DSymbol* imp = GCAllocator.instance.make!DSymbol(IMPORT_SYMBOL_NAME,
			CompletionKind.importSymbol, baseClass);
		symbol.addChild(imp, true);
		symbolScope.addSymbol(imp, false);
		if (baseClass.kind == CompletionKind.className)
		{
			auto s = GCAllocator.instance.make!DSymbol(SUPER_SYMBOL_NAME,
				CompletionKind.variableName, baseClass);
			symbolScope.addSymbol(s, true);
		}
	}
}

/**
 * Defers the lookup of a base class that is not visible yet because a module
 * imported at the class declaration is still being cached: the class's module
 * was reached from that module through an import cycle. The lookup is resolved
 * by resolveDeferredInheritance when the module is cached.
 *
 * Only for symbols of cached modules: the symbols of the document being
 * completed are freed after the request.
 */
void deferInheritance(DSymbol* symbol, const(TypeLookup)* lookup, Scope* sc,
	ref ModuleCache cache)
{
	if (symbol.symbolFile is null || symbol.symbolFile == "stdin")
		return;
	// copies of the imports: DeferredSymbol disposes its imports
	Imports loading;
	for (; sc !is null; sc = sc.parent)
	{
		foreach (item; sc.symbols)
		{
			DSymbol* im = item.ptr;
			if (im.kind == CompletionKind.importSymbol && im.type is null
				&& cache.isLoading(im.symbolFile))
				loading.insert(makeImportCopy(im.symbolFile));
		}
	}
	queueInheritance(symbol, lookup, loading, cache);
}

/**
 * Resolves a base class lookup deferred by deferInheritance: looks the base
 * class up in the modules of the deferred imports. Defers it again if it is
 * not found and some of these modules are still being cached.
 */
public void resolveDeferredInheritance(DSymbol* symbol, TypeLookup* lookup,
	ref Imports imports, ref ModuleCache cache)
{
	assert(lookup.kind == TypeLookupKind.inherit && lookup.breadcrumbs.length > 0);
	DSymbol* baseClass;
	foreach (im; imports[])
	{
		if (cache.isLoading(im.symbolFile))
			continue;
		DSymbol* moduleSymbol = cache.getModuleSymbol(im.symbolFile);
		if (moduleSymbol is null)
			continue;
		baseClass = moduleSymbol.getFirstPartNamed(lookup.breadcrumbs.front);
		if (baseClass !is null)
			break;
	}
	if (baseClass is null)
	{
		Imports loading;
		foreach (im; imports[])
			if (cache.isLoading(im.symbolFile))
				loading.insert(makeImportCopy(im.symbolFile));
		queueInheritance(symbol, lookup, loading, cache);
		return;
	}
	bool first = true;
	foreach (part; lookup.breadcrumbs[])
	{
		if (first)
		{
			first = false;
			continue;
		}
		auto symbols = baseClass.getPartsByName(part);
		if (symbols.length == 0)
			return;
		baseClass = symbols[0];
	}
	// the scope of the class's module is gone: only the inheritance link
	DSymbol* imp = GCAllocator.instance.make!DSymbol(IMPORT_SYMBOL_NAME,
		CompletionKind.importSymbol, baseClass);
	symbol.addChild(imp, true);
}

/// Queues a deferred inheritance lookup; the deferred symbol owns the import
/// copies in `loading` and a copy of the lookup. Nothing to wait for if empty.
private void queueInheritance(DSymbol* symbol, const(TypeLookup)* lookup,
	ref Imports loading, ref ModuleCache cache)
{
	if (loading.empty)
		return;
	DeferredSymbol* deferred = DeferredSymbolsAllocator.instance.make!DeferredSymbol(symbol);
	deferred.imports.insert(loading[]);
	TypeLookup* copy = TypeLookupsAllocator.instance.make!TypeLookup(TypeLookupKind.inherit);
	foreach (crumb; lookup.breadcrumbs[])
		copy.breadcrumbs.insert(crumb);
	deferred.typeLookups.insert(copy);
	cache.deferredSymbols.insert(deferred);
}

private DSymbol* makeImportCopy(istring symbolFile)
{
	DSymbol* copy = ImportsAllocator.instance.make!DSymbol(IMPORT_SYMBOL_NAME,
		CompletionKind.importSymbol);
	copy.symbolFile = symbolFile;
	return copy;
}

void resolveAliasThis(DSymbol* symbol,
	ref TypeLookups typeLookups, Scope* moduleScope, ref ModuleCache cache)
{
	foreach (aliasThis; typeLookups[].filter!(a => a.kind == TypeLookupKind.aliasThis))
	{
		assert(aliasThis.breadcrumbs.length > 0);
		auto parts = symbol.getPartsByName(aliasThis.breadcrumbs.front);
		if (parts.length == 0 || parts[0].type is null)
			continue;

		symbol.aliasThisSymbols ~= parts;

		DSymbol* s = GCAllocator.instance.make!DSymbol(IMPORT_SYMBOL_NAME,
			CompletionKind.importSymbol, parts[0].type);
		symbol.addChild(s, true);
		auto symbolScope = moduleScope.getScopeByCursor(s.location);
		if (symbolScope !is null)
			symbolScope.addSymbol(s, false);
	}
}

void resolveMixinTemplates(DSymbol* symbol,
	ref TypeLookups typeLookups, Scope* moduleScope, ref ModuleCache cache)
{
	foreach (mix; typeLookups[].filter!(a => a.kind == TypeLookupKind.mixinTemplate))
	{
		assert(mix.breadcrumbs.length > 0);
		auto symbols = moduleScope.getSymbolsByNameAndCursor(mix.breadcrumbs.front,
			symbol.location);
		if (symbols.length == 0)
			continue;
		auto currentSymbol = symbols[0];
		mix.breadcrumbs.popFront();
		foreach (m; mix.breadcrumbs[])
		{
			auto s = currentSymbol.getPartsByName(m);
			if (s.length == 0)
			{
				currentSymbol = null;
				break;
			}
			else
				currentSymbol = s[0];
		}
		if (currentSymbol !is null)
		{
			auto i = GCAllocator.instance.make!DSymbol(IMPORT_SYMBOL_NAME,
				CompletionKind.importSymbol, currentSymbol);
			i.ownType = false;
			symbol.addChild(i, true);
		}
	}
}

void resolveType(DSymbol* symbol, ref TypeLookups typeLookups,
	Scope* moduleScope, ref ModuleCache cache)
{
	// going through the lookups
	foreach(lookup; typeLookups) {
		if (lookup.kind == TypeLookupKind.varOrFunType)
			resolveTypeFromType(symbol, lookup, moduleScope, cache, null);
		// issue 94
		else if (lookup.kind == TypeLookupKind.inherit)
			resolveInheritance(symbol, typeLookups, moduleScope, cache);
		else if (lookup.kind == TypeLookupKind.templateInstantiation)
			resolveTemplateInstantiation(symbol, lookup, moduleScope, cache);
		else
			assert(false, "How did this happen?");
		}
}


void resolveTemplateInstantiation(DSymbol* symbol, TypeLookup* lookup,
	Scope* moduleScope, ref ModuleCache cache)
{
	if (moduleScope is null)
		return;

	// Get the template name from breadcrumbs
	if (lookup.breadcrumbs.empty)
		return;

	istring templateName = lookup.breadcrumbs.back;
	DSymbol*[] templateSymbols = moduleScope.getSymbolsByNameAndCursor(templateName, symbol.location);
	if (templateSymbols.length == 0)
	{
		symbol.typeSymbolName = templateName;
		return;
	}

	DSymbol* templateSymbol = templateSymbols[0];

	// Ensure we found a template
	if (templateSymbol.kind != CompletionKind.templateName
		&& templateSymbol.kind != CompletionKind.structName
		&& templateSymbol.kind != CompletionKind.className
		&& templateSymbol.kind != CompletionKind.unionName
		&& templateSymbol.qualifier != SymbolQualifier.templated)
	{
		symbol.type = templateSymbol;
		symbol.ownType = false;
		return;
	}

	// Create a new DSymbol for the instantiated type
	// This symbol will have its template parameters resolved
	auto instantiatedType = GCAllocator.instance.make!DSymbol(
		templateSymbol.name,
		templateSymbol.kind == CompletionKind.templateName
			? CompletionKind.structName : templateSymbol.kind);
	instantiatedType.location = symbol.location;
	instantiatedType.symbolFile = templateSymbol.symbolFile;
	instantiatedType.qualifier = templateSymbol.qualifier;

	// Get template parameter names from the template declaration
	import std.array : Appender;
	auto paramNamesAppender = Appender!(istring[])();
	foreach (child; templateSymbol.opSlice())
	{
		if (child.kind == CompletionKind.typeTmpParam
			|| child.kind == CompletionKind.aliasName)
		{
			paramNamesAppender.put(child.name);
		}
	}
	istring[] templateParamNames = paramNamesAppender.data;

	// Map template parameters to arguments
	// Create a substitution map for resolving member types
	DSymbol*[istring] substitutionMap;
	size_t argIndex = 0;
	foreach (argName; lookup.templateArguments[])
	{
		if (argIndex < templateParamNames.length)
		{
			// Try to resolve the argument type
			DSymbol* argType = moduleScope.getFirstSymbolByNameAndCursor(argName, symbol.location);
			if (argType is null)
			{
				// Create a fallback symbol
				argType = GCAllocator.instance.make!DSymbol(argName, CompletionKind.structName);
				argType.symbolFile = templateSymbol.symbolFile;
			}
			substitutionMap[templateParamNames[argIndex]] = argType;
		}
		argIndex++;
	}

	// Copy children from template, resolving template parameter types
	foreach (child; templateSymbol.opSlice())
	{
		if (child.kind == CompletionKind.typeTmpParam
			|| child.kind == CompletionKind.aliasName)
		{
			// Skip template parameters themselves, but add their resolved types as members
			if (child.name in substitutionMap)
			{
				auto resolvedChild = GCAllocator.instance.make!DSymbol(
					substitutionMap[child.name].name,
					CompletionKind.typeTmpParam,
					substitutionMap[child.name].type ? substitutionMap[child.name].type : substitutionMap[child.name]);
				resolvedChild.symbolFile = child.symbolFile;
				resolvedChild.ownType = false;
				instantiatedType.addChild(resolvedChild, true);
			}
		}
		else if (child.type !is null && child.type.name in substitutionMap)
		{
			// This member's type is a template parameter - resolve it
			auto resolvedMember = GCAllocator.instance.make!DSymbol(
				child.name,
				child.kind,
				substitutionMap[child.type.name]);
			resolvedMember.symbolFile = child.symbolFile;
			resolvedMember.callTip = child.callTip;
			resolvedMember.doc = child.doc;
			resolvedMember.protection = child.protection;
			resolvedMember.qualifier = child.qualifier;
			instantiatedType.addChild(resolvedMember, true);
		}
		else
		{
			// Copy other children as-is
			auto copiedChild = GCAllocator.instance.make!DSymbol(
				child.name,
				child.kind,
				child.type);
			copiedChild.symbolFile = child.symbolFile;
			copiedChild.callTip = child.callTip;
			copiedChild.doc = child.doc;
			copiedChild.protection = child.protection;
			copiedChild.qualifier = child.qualifier;
			copiedChild.ownType = false;
			instantiatedType.addChild(copiedChild, true);
		}
	}

	symbol.type = instantiatedType;
	symbol.ownType = true;
}

void typeSwap(ref DSymbol* currentSymbol)
{
	while (currentSymbol !is null && currentSymbol.type !is currentSymbol
		&& (currentSymbol.kind == CompletionKind.variableName
			|| currentSymbol.kind == CompletionKind.importSymbol
			|| currentSymbol.kind == CompletionKind.withSymbol
			|| currentSymbol.kind == CompletionKind.aliasName))
		currentSymbol = currentSymbol.type;
}
