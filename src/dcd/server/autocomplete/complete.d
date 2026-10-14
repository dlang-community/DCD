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

module dcd.server.autocomplete.complete;

import std.algorithm;
import std.array;
import std.conv;
import std.experimental.allocator;
import std.experimental.logger;
import std.file;
import std.path;
import std.range : assumeSorted;
import std.string;
import std.typecons;
import std.exception : enforce;

import dcd.server.autocomplete.util;

import dparse.lexer;
import dparse.rollback_allocator;

import dsymbol.builtin.names;
import dsymbol.builtin.symbols;
import dsymbol.conversion;
import dsymbol.modulecache;
import dsymbol.scope_;
import dsymbol.string_interning;
import dsymbol.symbol;
import dsymbol.ufcs;
import dsymbol.utils;

import dcd.common.constants;
import dcd.common.messages;

enum CalltipHint {
	none, // asserts false if passed into setCompletion with CompletionType.calltips
	regularArguments,
	templateArguments,
	indexOperator,
}

/**
 * Handles autocompletion
 * Params:
 *     request = the autocompletion request
 * Returns:
 *     the autocompletion response
 */
public AutocompleteResponse complete(const AutocompleteRequest request,
	ref ModuleCache moduleCache)
{
	AutocompleteResponse response = completeImpl(request, moduleCache);

	// Hide implementation-reserved names (__-prefixed, D spec 2.8) from
	// identifier lists only; calltips and keywords are exempt (see
	// isImplementationReservedName).
	if (response.completionType == CompletionType.identifiers)
		response.completions = response.completions.filter!(
			a => !isImplementationReservedName(a.identifier, a.kind)).array;
	return response;
}

private AutocompleteResponse completeImpl(const AutocompleteRequest request,
	ref ModuleCache moduleCache)
{
	const(Token)[] tokenArray;
	// clampedBucketCount guards against the empty-document crash
	// (optimalBucketCount(0) == 0 is rejected by StringCache)
	auto stringCache = StringCache(clampedBucketCount(request.sourceCode.length));
	auto beforeTokens = getTokensBeforeCursor(request.sourceCode,
		request.cursorPosition, stringCache, tokenArray);
	AutocompleteResponse response;

	// `import |` - the cursor is right after the import keyword with no
	// module name typed yet. Route it to the import completion with an
	// empty partial so the available modules/packages are offered (the
	// same result as `import s|`, minus the prefix filter). This must
	// happen before the keyword faking below, which would otherwise turn
	// the trailing `import` keyword into an identifier and send the
	// request to dot completion. The keyword token itself is passed
	// through: setImportCompletions only looks at identifier tokens, so
	// it contributes neither a partial nor a module path component.
	if (beforeTokens.length && beforeTokens[$ - 1] == tok!"import")
	{
		AutocompleteResponse importResponse;
		setImportCompletions(beforeTokens[$ - 1 .. $], importResponse, moduleCache);
		return importResponse;
	}

	// `@|` - the cursor is right after an `@` (or after `@` plus a partial
	// identifier, e.g. `@no`). Offer the @-spelled attributes. This must
	// happen before the keyword faking below: `@safe` lexes as `@` +
	// keyword `safe`, and the faking would turn the trailing keyword into
	// an identifier and route the request to dot completion, where the
	// partial "safe" matches nothing.
	if (atAttributeCompletion(beforeTokens, response))
		return response;

// `case |` / `case re|` - offer the switch condition's enum members,
	// filtered by the partial and the values already used in earlier case
	// labels. Must run before the keyword faking below.
	if (switchCaseCompletion(beforeTokens, tokenArray,
		request.cursorPosition, moduleCache, response))
		return response;

	// `scope(e|`, `version(lin|`, `pragma(in|`, `__traits(is|` - a partial
	// identifier inside a keyword's parenthesized argument list. Must run
	// before the keyword faking below, which would misroute it to dot
	// completion.
	if (keywordParenPartialCompletion(beforeTokens, request.cursorPosition,
		response))
		return response;

	// `is(T == |` - the type-comparison position of an is expression:
	// offer the `is(T == X)` keywords (struct, class, integral, ...).
	// The `==` is an operator token no other path handles, so the
	// request would otherwise return nothing.
	{
		string isPartial;
		if (isTypeComparisonPosition(beforeTokens, request.cursorPosition,
			isPartial))
		{
			response.completionType = CompletionType.identifiers;
			foreach (completion; isTypeComparisons)
			{
				if (isPartial.length
					&& !completion.identifier.startsWith(isPartial))
					continue;
				response.completions ~= AutocompleteResponse.Completion(
					completion.identifier,
					CompletionKind.keyword,
					null, null, 0, // definition, symbol path+location
					completion.ddoc
				);
			}
			return response;
		}
	}

	// `if (|`, `while (|`, `for (|`, ... - the cursor is right after the
	// opening paren of a statement keyword, or after a binary operator
	// inside one (`if (foo == |`). An expression starts there, so offer
	// the symbols visible at the cursor. Without this the request falls
	// through to dot completion, whose dispatch has no case for a
	// trailing `(` preceded by a statement keyword or a binary operator.
	// Must run after the is(T == handler: `is(T == |` is also a binary
	// operator inside an unclosed paren, but the is keywords are the
	// better answer there.
	// `cast(bool) |` - the operand position of a cast expression: an
	// expression starts there too, but getExpression strips the cast
	// (it applies to a FOLLOWING expression), leaving an empty
	// expression that no dispatch case handles.
	if (isExpressionPosition(beforeTokens)
		|| isCastOperandPosition(beforeTokens))
	{
		RollbackAllocator rba;
		ScopeSymbolPair pair = generateAutocompleteTrees(tokenArray, &rba,
			request.cursorPosition, moduleCache);
		scope(exit) pair.destroy();
		response.setCompletions(pair.scope_, getExpression(beforeTokens),
			request.cursorPosition, CompletionType.identifiers, CalltipHint.none, "");
		if (!pair.ufcsSymbols.empty)
		{
			response.completions ~= pair.ufcsSymbols.map!(s =>
				makeSymbolCompletionInfo(s, CompletionKind.ufcsName)).array;
			response.completionType = CompletionType.identifiers;
		}
		return response;
	}

	// `new |` and `new const(|` - the cursor is right after the new
	// keyword (possibly followed by a type constructor and its opening
	// paren) with no type name typed yet. Offer the symbols visible at
	// the cursor (the type to construct). Must run before the keyword
	// faking below, which would otherwise turn the trailing `new`
	// keyword into an identifier and send the request to dot completion,
	// where the partial "new" matches nothing.
	{
		// The tokens after `new` that still expect a type: nothing, or a
		// type constructor's opening paren (`new const(`).
		size_t newPrefix = 1;
		if (beforeTokens.length >= 3
			&& beforeTokens[$ - 1] == tok!"("
			&& beforeTokens[$ - 2].type.among(tok!"const", tok!"immutable", tok!"shared")
			&& beforeTokens[$ - 3] == tok!"new")
			newPrefix = 3;
		if (beforeTokens.length >= newPrefix
			&& beforeTokens[$ - newPrefix] == tok!"new")
		{
			RollbackAllocator rba;
			ScopeSymbolPair pair = generateAutocompleteTrees(tokenArray, &rba,
				request.cursorPosition, moduleCache);
			scope(exit) pair.destroy();
			response.setCompletions(pair.scope_,
				getExpression(beforeTokens[0 .. $ - newPrefix]),
				request.cursorPosition, CompletionType.identifiers, CalltipHint.none, "");
			// Only type-ish symbols can follow: aggregates, aliases,
			// templates, enums, basic types and the type constructors
			// const/immutable/shared (for `new const(Foo)`). Functions,
			// variables, modules, packages and the __LINE__-style
			// keywords are not types and are dropped.
			response.completions = response.completions.filter!(
				a => isCastableType(a.identifier, cast(CompletionKind) a.kind, false)).array;
			// The type constructors are keywords, not scope symbols, so
			// they are not in the list above - add them explicitly.
			foreach (tc; ["const", "immutable", "shared"])
				response.completions ~= AutocompleteResponse.Completion(
					tc, CompletionKind.keyword, null, null, 0);
			return response;
		}
	}

	// `cast(|` and `cast(const(|` - the cursor is inside the type
	// parens of a cast expression with no type name typed yet. Offer
	// the symbols visible at the cursor (the type to cast to). Like
	// the `new` case this must run before the keyword faking and the
	// calltip dispatch, which would otherwise resolve `cast` (or the
	// type constructor) as a callee and return nothing.
	{
		// The tokens after `cast` that still expect a type: the opening
		// paren (`cast(`), or a type constructor's opening paren
		// (`cast(const(`).
		size_t castPrefix = 2;
		if (beforeTokens.length >= 4
			&& beforeTokens[$ - 1] == tok!"("
			&& beforeTokens[$ - 2].type.among(tok!"const", tok!"immutable", tok!"shared")
			&& beforeTokens[$ - 4] == tok!"cast")
			castPrefix = 4;
		if (beforeTokens.length >= castPrefix
			&& beforeTokens[$ - castPrefix] == tok!"cast"
			&& beforeTokens[$ - castPrefix + 1] == tok!"(")
		{
			RollbackAllocator rba;
			ScopeSymbolPair pair = generateAutocompleteTrees(tokenArray, &rba,
				request.cursorPosition, moduleCache);
			scope(exit) pair.destroy();
			response.setCompletions(pair.scope_,
				getExpression(beforeTokens[0 .. $ - castPrefix]),
				request.cursorPosition, CompletionType.identifiers, CalltipHint.none, "");
			// The same type-ish filter as `new`, except that `void` and
			// the string aliases ARE valid cast targets (`cast(void)f()`,
			// `cast(string)"x"`).
			response.completions = response.completions.filter!(
				a => isCastableType(a.identifier, cast(CompletionKind) a.kind, true)).array;
			foreach (tc; ["const", "immutable", "shared"])
				response.completions ~= AutocompleteResponse.Completion(
					tc, CompletionKind.keyword, null, null, 0);
			return response;
		}
	}

	// `if (1) |`, `else |`, `scope(exit) |`, `version(none) |` - the
	// cursor is at a statement-body position: right after the closing
	// paren of a statement keyword's condition (`if (...)`, `while (...)`,
	// `foreach (...)`, `scope(exit)`, `version(...)`, ...), or right
	// after a body-introducing keyword with no paren (`else`, `try`,
	// `finally`, `do`). A statement - or a declaration (`if (1) int x;`
	// is valid D) - starts there, so offer the same completions as a
	// fresh statement after `;`: the symbols visible at the cursor plus
	// the declaration attributes. Without this the request falls
	// through to dot completion, whose dispatch has no case for a
	// trailing `)` or these keywords, and returns nothing.
	// Must run before the keyword faking below, which would turn a
	// trailing `else`/`try`/`do`/`finally` keyword into an identifier
	// and send the request to dot completion, where it matches nothing.
	{
		string statementBodyPartial;
		size_t constructStart;
		if (isStatementBodyPosition(beforeTokens, request.cursorPosition,
			statementBodyPartial, constructStart))
		{
			RollbackAllocator rba;
			ScopeSymbolPair pair = generateAutocompleteTrees(tokenArray, &rba,
				request.cursorPosition, moduleCache);
			scope(exit) pair.destroy();
			// Everything from the construct start on belongs to the
			// statement being typed (`if (1) wi|`), not to an expression
			// before it. getExpression of the tokens before the construct
			// is empty (they end at a boundary or the construct keyword),
			// so setCompletions walks the cursor scope - the same
			// behavior as a fresh statement after `;`.
			response.setCompletions(pair.scope_,
				getExpression(beforeTokens[0 .. constructStart]),
				request.cursorPosition, CompletionType.identifiers, CalltipHint.none,
				statementBodyPartial is null ? "" : statementBodyPartial);
			if (!pair.ufcsSymbols.empty)
			{
				response.completions ~= pair.ufcsSymbols.map!(s =>
					makeSymbolCompletionInfo(s, CompletionKind.ufcsName)).array;
				response.completionType = CompletionType.identifiers;
			}
			// A declaration can start here (`if (1) pure int x;`), so the
			// declaration attributes are offered alongside the scope
			// symbols, like after `;`/`{`/`}`. A statement can start here
			// too, so the statement keywords are offered on a partial,
			// like at a fresh-statement partial (`; re|`).
			setDeclarationAttributeCompletions(response,
				statementBodyPartial is null ? null : statementBodyPartial);
			if (statementBodyPartial.length)
				setStatementKeywordCompletions(response, statementBodyPartial);
			return response;
		}
	}

	// allows to get completion on keyword, typically "is"
	if (beforeTokens.length &&
		(isKeyword(beforeTokens[$-1].type) || isBasicType(beforeTokens[$-1].type)))
	{
		Token* fakeIdent = cast(Token*) (&beforeTokens[$-1]);
		fakeIdent.text = str(fakeIdent.type);
		fakeIdent.type = tok!"identifier";
	}

	// `void mama() |` / `void mama() pu|` - the cursor is in the function
	// attribute position: right after a function's parameter list, where
	// attributes like `pure`, `nothrow` or `@safe` may be written. Offer
	// them instead of the (bogus) member completion on the function
	// symbol that this position would otherwise produce.
	if (isFunctionAttributePosition(beforeTokens))
	{
		string partial;
		if (beforeTokens.length && beforeTokens[$ - 1] == tok!"identifier")
		{
			auto t = beforeTokens[$ - 1];
			// A partial only when the cursor is ON the identifier (mid-word
			// or adjacent); a gap means the word is complete and the user
			// is typing the next attribute.
			if (request.cursorPosition <= t.index + t.text.length)
				partial = t.text[0 .. request.cursorPosition - t.index];
		}
		setFunctionAttributeCompletions(response, partial,
			isInsideAggregate(beforeTokens));
		return response;
	}

	// `void mama(|` / `void mama(int a, |` - the cursor is inside the
	// parameter list of a function declaration being typed. Offer the
	// parameter storage classes (`ref`, `scope`, `in`, `out`, ...) and
	// the symbols visible at the cursor (types for the parameter).
	// This must run before the calltip detection: the calltip path would
	// try to resolve the function being declared as a call expression,
	// which finds nothing (the declaration is not complete yet) and
	// yields an empty response.
	if (isParameterListPosition(beforeTokens))
	{
		string partial;
		auto paramListTokens = beforeTokens;
		if (beforeTokens.length && beforeTokens[$ - 1] == tok!"identifier")
		{
			auto t = beforeTokens[$ - 1];
			// A partial only when the cursor is ON the identifier (mid-word
			// or adjacent); a gap means the word is complete and the user
			// is typing the next storage class.
			if (request.cursorPosition <= t.index + t.text.length)
				partial = t.text[0 .. request.cursorPosition - t.index];
			// Pop the partial before resolving the scope: the chain
			// resolver would try to resolve it as a symbol (a warning and
			// no scope symbols).
			paramListTokens = beforeTokens[0 .. $ - 1];
		}
		setParameterStorageClassCompletions(response, partial);
		// The parameter's TYPE can also be a user-defined symbol: offer
		// the scope symbols alongside the storage classes (the same
		// fresh-statement behavior as after `;`/`{`/`}`), filtered by
		// the same partial. `partial` may be null (nothing typed):
		// setCompletions only walks the cursor scope for a non-null
		// partial, so pass "" (no prefix filter) in that case.
		RollbackAllocator rba;
		ScopeSymbolPair pair = generateAutocompleteTrees(tokenArray, &rba,
			request.cursorPosition, moduleCache);
		scope(exit) pair.destroy();
		response.setCompletions(pair.scope_, getExpression(paramListTokens),
			request.cursorPosition, CompletionType.identifiers, CalltipHint.none,
			partial is null ? "" : partial);
		if (!pair.ufcsSymbols.empty)
		{
			response.completions ~= pair.ufcsSymbols.map!(s =>
				makeSymbolCompletionInfo(s, CompletionKind.ufcsName)).array;
			response.completionType = CompletionType.identifiers;
		}
		return response;
	}

	const bool dotId = beforeTokens.length >= 2 &&
		beforeTokens[$-1] == tok!"identifier" && beforeTokens[$-2] == tok!".";

	// Named-argument completion: the cursor is on a partial identifier at
	// an argument-NAME position of a call (`foo(al|`, `foo(alpha: 1, be|`).
	// Offer the callee's parameter names that are not already used. Must
	// run before the calltip detection: a partial identifier is not a
	// calltip position, so the request would otherwise fall through to dot
	// completion and offer only scope symbols.
	// For LSP completion requests the bare `(`/`,` positions fire too.
	{
		AutocompleteResponse namedArgs;
		if (namedArgumentCompletion(beforeTokens, tokenArray,
			request.cursorPosition, moduleCache, namedArgs, request.lspCompletion))
			return namedArgs;
	}

	// Struct-initializer completion: the cursor is at a field-NAME
	// position of a `{ field: value, ... }` initializer
	// (`Person p = { na|`, `Person p = { name: "A", |`). Offer the
	// initialized aggregate's fields that are not already initialized.
	// Must run before the calltip/import/dot dispatch: the comma inside
	// an initializer would otherwise be treated as call arguments, and
	// the fresh-statement path would offer every symbol in scope.
	{
		AutocompleteResponse structInit;
		if (structInitializerCompletion(beforeTokens, tokenArray,
			request.cursorPosition, moduleCache, structInit))
			return structInit;
	}

	// detects if the completion request uses the current module `ModuleDeclaration`
	// as access chain. In this case removes this access chain, and just keep the dot
	// because within a module semantic is the same (`myModule.stuff` -> `.stuff`).
	if (tokenArray.length >= 3 && tokenArray[0] == tok!"module" && beforeTokens.length &&
		(beforeTokens[$-1] == tok!"." || dotId))
	{
		const moduleDeclEndIndex = tokenArray.countUntil!(a => a.type == tok!";");
		bool beginsWithModuleName;
		// enough room for the module decl and the fqn...
		if (moduleDeclEndIndex != -1 && beforeTokens.length >= moduleDeclEndIndex * 2)
			foreach (immutable i; 0 .. moduleDeclEndIndex)
		{
			const expectIdt = bool(i & 1);
			const expectDot = !expectIdt;
			const j = beforeTokens.length - moduleDeclEndIndex + i - 1 - ubyte(dotId);

			// verify that the chain is well located after an expr or a decl
			if (i == 0)
			{
				if (!beforeTokens[j].type.among(tok!"{", tok!"}", tok!";",
					tok!"[", tok!"(", tok!",",  tok!":"))
						break;
			}
			// then compare the end of the "before tokens" (access chain)
			// with the firsts (ModuleDeclaration)
			else
			{
				// even index : must be a dot
				if (expectDot &&
					(tokenArray[i].type != tok!"." || beforeTokens[j].type != tok!"."))
						break;
				// odd index : identifiers must match
				else if (expectIdt &&
					(tokenArray[i].type != tok!"identifier" || beforeTokens[j].type != tok!"identifier" ||
					tokenArray[i].text != beforeTokens[j].text))
						break;
			}
			if (i == moduleDeclEndIndex - 1)
				beginsWithModuleName = true;
		}


		// replace the "before tokens" with a pattern making the remaining
		// parts of the completion process think that it's a "Module Scope Operator".
		if (beginsWithModuleName)
		{
			if (dotId)
				beforeTokens = assumeSorted([const Token(tok!"{"), const Token(tok!"."),
					cast(const) beforeTokens[$-1]]);
			else
				beforeTokens = assumeSorted([const Token(tok!"{"), const Token(tok!".")]);
		}
	}

	size_t parenIndex;
	auto calltipHint = getCalltipHint(beforeTokens, parenIndex);

	final switch (calltipHint) with (CalltipHint) {
	case regularArguments, templateArguments, indexOperator:
		return calltipCompletion(beforeTokens[0 .. parenIndex], tokenArray,
			request.cursorPosition, moduleCache, calltipHint);
	case none:
		// could be import or dot completion
		if (beforeTokens.length < 2){
			break;
		}

		ImportKind kind = determineImportKind(beforeTokens);
		if (kind == ImportKind.neither)
		{
			if (beforeTokens.isUdaExpression)
				beforeTokens = beforeTokens[$ - 1 .. $];
			return dotCompletion(beforeTokens, tokenArray, request.cursorPosition,
				moduleCache);
		}
		return importCompletion(beforeTokens, kind, moduleCache);
	}
	return dotCompletion(beforeTokens, tokenArray, request.cursorPosition, moduleCache);
}

/**
 * Handles dot completion for identifiers and types.
 * Params:
 *     beforeTokens = the tokens before the cursor
 *     tokenArray = all tokens in the file
 *     cursorPosition = the cursor position in bytes
 * Returns:
 *     the autocompletion response
 */
AutocompleteResponse dotCompletion(T)(T beforeTokens, const(Token)[] tokenArray,
	size_t cursorPosition, ref ModuleCache moduleCache)
{
	AutocompleteResponse response;

	// Partial symbol name appearing after the dot character and before the
	// cursor.
	string partial;

	// Type of the token before the dot, or identifier if the cursor was at
	// an identifier.
	IdType significantTokenType;

	if (beforeTokens.length >= 1 && beforeTokens[$ - 1] == tok!"identifier")
	{
		// Set partial to the slice of the identifier between the beginning
		// of the identifier and the cursor. This improves the completion
		// responses when the cursor is in the middle of an identifier instead
		// of at the end
		auto t = beforeTokens[$ - 1];
		if (cursorPosition - t.index >= 0 && cursorPosition - t.index <= t.text.length)
		{
			partial = t.text[0 .. cursorPosition - t.index];
			// issue 442 - prevent `partial` to start in the middle of a MBC
			// since later there's a non-nothrow call to `toUpper`
			import std.utf : validate, UTFException;
			try validate(partial);
			catch (UTFException)
			{
				import std.experimental.logger : warning;
				warning("cursor positioned within a UTF sequence");
				partial = "";
			}
		}
		significantTokenType = partial.length ? tok!"identifier" : tok!"";
		beforeTokens = beforeTokens[0 .. $ - 1];
	}
	else if (beforeTokens.length >= 2 && beforeTokens[$ - 1] == tok!".")
		significantTokenType = beforeTokens[$ - 2].type;
	else if (beforeTokens.empty || beforeTokens[$ - 1].type.among(
		tok!"{", tok!"}", tok!";", tok!":", tok!"(", tok!"[", tok!",", tok!"="))
	{
		// Fresh statement position with nothing typed (including the very
		// beginning of the file, e.g. the line before a declaration):
		// offer every symbol visible at the cursor. setCompletions only
		// walks the cursor scope when `partial` is non-null, so pass ""
		// (no prefix filter). `=` is an initializer position (`auto m = |`):
		// an expression starts there, so the same scope symbols apply.
		RollbackAllocator rba;
		ScopeSymbolPair pair = generateAutocompleteTrees(tokenArray, &rba,
			cursorPosition, moduleCache);
		scope(exit) pair.destroy();
		response.setCompletions(pair.scope_, getExpression(beforeTokens),
			cursorPosition, CompletionType.identifiers, CalltipHint.none, "");
		if (!pair.ufcsSymbols.empty)
		{
			response.completions ~= pair.ufcsSymbols.map!(s =>
				makeSymbolCompletionInfo(s, CompletionKind.ufcsName)).array;
			response.completionType = CompletionType.identifiers;
		}
		// A declaration can start here (`; pure void f()`, `} @safe int x`),
		// so the declaration attributes are offered alongside the scope
		// symbols. Only for the boundaries that start declarations; `(`, `[`
		// and `,` are argument positions where attributes are invalid.
		if (beforeTokens.empty
			|| beforeTokens[$ - 1].type.among(tok!";", tok!"}", tok!"{"))
			setDeclarationAttributeCompletions(response, null);
		return response;
	}
	else
		return response;
	switch (significantTokenType)
	{
	mixin(STRING_LITERAL_CASES);
		foreach (symbol; arraySymbols)
			response.completions ~= makeSymbolCompletionInfo(symbol, symbol.kind);
		goto case;
	mixin(TYPE_IDENT_CASES);
	case tok!")":
	case tok!"]":
		RollbackAllocator rba;
		ScopeSymbolPair pair = generateAutocompleteTrees(tokenArray, &rba, cursorPosition, moduleCache);
		scope(exit) pair.destroy();
		response.setCompletions(pair.scope_, getExpression(beforeTokens),
			cursorPosition, CompletionType.identifiers, CalltipHint.none, partial);
		if (!pair.ufcsSymbols.empty) {
			response.completions ~= pair.ufcsSymbols.map!(s => makeSymbolCompletionInfo(s, CompletionKind.ufcsName)).array;
			// Setting CompletionType in case of none symbols are found via setCompletions, but we have UFCS symbols.
			response.completionType = CompletionType.identifiers;
		}
		// The built-in `.offsetof` property applies to field access
		// expressions only (e.g. `s.field.` or `Type.field.`), never to a
		// type or a plain value, so it lives in no property tree. Offer it
		// when the expression before the dot resolves to a field symbol.
		// setCompletions swaps the last chain element for its TYPE (that is
		// where alignof/sizeof come from), which loses field-ness, so
		// re-resolve the same expression with location semantics: the last
		// token is then kept as the symbol itself.
		if (partial.empty || "offsetof".startsWith(partial))
		{
			auto expression = getExpression(beforeTokens);
			// Strip the trailing dot(s): the chain resolver swaps every
			// non-final element with its type, and the dot the user just
			// typed would make the field non-final.
			size_t expressionLength = expression.length;
			while (expressionLength > 0 && expression[expressionLength - 1] == tok!".")
				expressionLength--;
			auto fieldSymbols = getSymbolsByTokenChain(pair.scope_,
				expression[0 .. expressionLength], cursorPosition,
				CompletionType.location);
			if (fieldSymbols.length > 0 && fieldSymbols[0].isAggregateField
				&& !response.completions.canFind!(a => a.identifier == "offsetof"))
			{
				response.completions ~= makeSymbolCompletionInfo(
					offsetofSymbol, offsetofSymbol.kind);
			}
		}
		// A partial identifier at a declaration start (`; pu|`, `{ pu|`,
		// `pure no|`, or the very beginning of the file): a declaration can
		// start with an attribute, so offer them alongside the scope symbols.
		if (partial.length
			&& isDeclarationAttributeStart(beforeTokens, tokenArray, partial))
			setDeclarationAttributeCompletions(response, partial);
		// A partial identifier at a statement start: offer the
		// matching statement keywords alongside the scope symbols.
		if (partial.length && isStatementStart(beforeTokens, tokenArray))
			setStatementKeywordCompletions(response, partial);
		break;
	//  these tokens before a "." mean "Module Scope Operator"
	case tok!":":
	case tok!"(":
	case tok!"[":
	case tok!"{":
	case tok!";":
	case tok!"}":
	case tok!",":
		RollbackAllocator rba;
		ScopeSymbolPair pair = generateAutocompleteTrees(tokenArray, &rba, 1, moduleCache);
		scope(exit) pair.destroy();
		response.setCompletions(pair.scope_, getExpression(beforeTokens),
			1, CompletionType.identifiers, CalltipHint.none, partial);
		// Ditto for the module-scope-operator path.
		if (partial.length && isStatementStart(beforeTokens, tokenArray))
			setStatementKeywordCompletions(response, partial);
		break;
	default:
		break;
	}
	return response;
}

deprecated("Use `calltipCompletion` instead") alias parenCompletion = calltipCompletion;
/**
 * Handles calltip completion for function calls and some keywords
 * Params:
 *     beforeTokens = the tokens before the cursor
 *     tokenArray = all tokens in the file
 *     cursorPosition = the cursor position in bytes
 * Returns:
 *     the autocompletion response
 */
AutocompleteResponse calltipCompletion(T)(T beforeTokens,
	const(Token)[] tokenArray, size_t cursorPosition, ref ModuleCache moduleCache,
	CalltipHint calltipHint = CalltipHint.none)
{
	AutocompleteResponse response;
	immutable(ConstantCompletion)[] completions;
	auto significantTokenId = getSignificantTokenId(beforeTokens);

	switch (significantTokenId)
	{
	case tok!"__traits":
		completions = traits;
		goto fillResponse;
	case tok!"scope":
		completions = scopes;
		goto fillResponse;
	case tok!"version":
		completions = predefinedVersions;
		goto fillResponse;
	case tok!"extern":
		completions = linkages;
		goto fillResponse;
	case tok!"pragma":
		completions = pragmas;
	fillResponse:
		response.completionType = CompletionType.identifiers;
		foreach (completion; completions)
		{
			response.completions ~= AutocompleteResponse.Completion(
				completion.identifier,
				CompletionKind.keyword,
				null, null, 0, // definition, symbol path+location
				completion.ddoc
			);
		}
		break;
	case tok!"characterLiteral":
	case tok!"doubleLiteral":
	case tok!"floatLiteral":
	case tok!"identifier":
	case tok!"idoubleLiteral":
	case tok!"ifloatLiteral":
	case tok!"intLiteral":
	case tok!"irealLiteral":
	case tok!"longLiteral":
	case tok!"realLiteral":
	case tok!"uintLiteral":
	case tok!"ulongLiteral":
	case tok!"this":
	case tok!"super":
	case tok!")":
	case tok!"]":
	mixin(STRING_LITERAL_CASES);
		RollbackAllocator rba;
		ScopeSymbolPair pair = generateAutocompleteTrees(tokenArray, &rba, cursorPosition, moduleCache);
		scope(exit) pair.destroy();
		// We remove by 2 when the calltip hint is !( else remove by 1.
		auto endOffset = beforeTokens.isTemplateBangParen ? 2 : 1;
		auto expression = getExpression(beforeTokens[0 .. $ - endOffset]);
		response.setCompletions(pair.scope_, expression,
			cursorPosition, CompletionType.calltips, calltipHint);
		if (!pair.ufcsSymbols.empty) {
			response.completions ~= pair.ufcsSymbols.map!(s => makeSymbolCompletionInfo(s, CompletionKind.ufcsName)).array;
			// Setting CompletionType in case of none symbols are found via setCompletions, but we have UFCS symbols.
			response.completionType = CompletionType.calltips;
		}
		break;
	default:
		break;
	}
	return response;
}

IdType getSignificantTokenId(T)(T beforeTokens)
{
	auto significantTokenId = beforeTokens[$ - 2].type;
	if (beforeTokens.isTemplateBangParen)
	{
		return beforeTokens[$ - 3].type;
	}
	return significantTokenId;
}

/**
 * Whether `identifier` (of the given completion kind) names a type or a
 * type constructor, i.e. can appear at a type position: aggregates
 * (class/struct/union/interface), aliases, templates, enums, basic
 * types, and `const`/`immutable`/`shared` (for `new const(Foo)` /
 * `cast(const(Foo))`). Functions, variables, modules, packages and the
 * __LINE__-style keywords are not types and are excluded.
 *
 * `allowVoidAndStrings` selects between the `new` and `cast` rules:
 * after `new`, `void` ("cannot create a void") and the string aliases
 * ("missing length argument for array") are invalid, while both are
 * valid cast targets (`cast(void)f()`, `cast(string)"x"`).
 */
private bool isCastableType(string identifier, CompletionKind kind,
	bool allowVoidAndStrings)
{
	switch (kind)
	{
	case CompletionKind.className:
	case CompletionKind.structName:
	case CompletionKind.unionName:
	case CompletionKind.interfaceName:
	case CompletionKind.templateName:
	case CompletionKind.mixinTemplateName:
	case CompletionKind.enumName:
	case CompletionKind.typeTmpParam:
		return true;
	case CompletionKind.aliasName:
		if (allowVoidAndStrings)
			return true;
		// `string`/`wstring`/`dstring` are aliases to arrays; the
		// compiler rejects them after `new` ("missing length argument
		// for array"). Other aliases (size_t, user aliases to types)
		// are fine.
		return identifier.among("string", "wstring", "dstring") == 0;
	case CompletionKind.keyword:
		// Basic types lex as keywords. The type constructors are valid
		// at both positions.
		return identifier.among("const", "immutable", "shared") != 0
			|| (isBasicTypeTokenName(identifier)
				&& (allowVoidAndStrings || identifier != "void"));
	default:
		return false;
	}
}

/**
 * Whether `name` is the spelling of a basic type token (`int`, `bool`,
 * ...). The completion kinds do not distinguish basic types from other
 * keywords, so the identifier text is matched against the token names.
 */
bool isBasicTypeTokenName(string name)
{
	switch (name)
	{
	foreach (T; BasicTypes)
	{
	case str(T):
		return true;
	}
	default:
		return false;
	}
}

/**
 * Whether the cursor is at a position where an expression is expected
 * but no completion path handles it: right after the opening paren of
 * a statement keyword (`if (|`, `while (|`, `for (|`, `catch (|`,
 * `switch (|`, `with (`), after a binary operator inside an unclosed
 * paren (`if (foo == |`, `foo(a + |`), or right after the opening paren
 * of a parenthesized expression (`(|`, `= (|`).
 */
private bool isExpressionPosition(T)(T beforeTokens)
{
	if (beforeTokens.empty)
		return false;
	// `if (|` - the opening paren of a statement keyword.
	if (beforeTokens[$ - 1] == tok!"("
		&& beforeTokens.length >= 2
		&& beforeTokens[$ - 2].type.among(
			tok!"if", tok!"while", tok!"for", tok!"foreach", tok!"foreach_reverse",
			tok!"catch", tok!"switch", tok!"with", tok!"synchronized"))
		return true;
	// `(|` - the opening paren of a parenthesized expression: preceded
	// by a statement boundary, `{`, `=`, `,`, or another `(` (a nested
	// or argument position). An expression starts inside it.
	if (beforeTokens[$ - 1] == tok!"("
		&& beforeTokens.length >= 2
		&& beforeTokens[$ - 2].type.among(
			tok!"{", tok!"}", tok!";", tok!"=", tok!",", tok!"(", tok!"[", tok!"return"))
		return true;
	// `if (foo == |` - a binary operator inside an unclosed paren.
	if (isBinaryOperator(beforeTokens[$ - 1].type))
	{
		// The operator must sit inside an unclosed paren (a call, a
		// condition, ...), or follow a complete operand (an
		// identifier, literal or closing paren) - the right-hand side
		// is an expression position either way. Statement-level `= |`
		// is handled by the fresh-statement path of dotCompletion.
		if (innermostUnclosedOpener(beforeTokens, tok!"(", tok!")") != size_t.max)
			return true;
		return beforeTokens.length >= 2
			&& (beforeTokens[$ - 2] == tok!")"
				|| beforeTokens[$ - 2] == tok!"]"
				|| beforeTokens[$ - 2] == tok!"identifier"
				|| isBasicType(beforeTokens[$ - 2].type)
				|| isNumberLiteral(beforeTokens[$ - 2].type));
	}
	return false;
}

/**
 * Whether the cursor is at a statement-body position: right after the
 * closing paren of a statement keyword's condition (`if (...) |`,
 * `while (...) |`, `foreach (...) |`, `scope(exit) |`,
 * `version(...) |`, ...), or right after a body-introducing keyword
 * with no paren (`else |`, `try |`, `finally |`, `do |`). A statement
 * or declaration starts there.
 *
 * Returns the partial identifier being typed, if any, via `partial`
 * (null when nothing is typed), and the start of the statement
 * construct via `constructStart`: the index of the `(` (paren case)
 * or of the keyword (keyword case). Everything from there on belongs
 * to the construct and must not be resolved as an expression.
 */
private bool isStatementBodyPosition(T)(T beforeTokens,
	size_t cursorPosition, out string partial, out size_t constructStart)
{
	partial = null;
	constructStart = beforeTokens.length;
	if (beforeTokens.empty)
		return false;

	// The partial identifier being typed, if any. Only when the cursor
	// is ON the identifier (mid-word or adjacent); a gap means the word
	// is complete and the user is typing the next one.
	size_t end = beforeTokens.length;
	if (beforeTokens[end - 1] == tok!"identifier")
	{
		auto t = beforeTokens[end - 1];
		if (cursorPosition <= t.index + t.text.length)
		{
			partial = t.text[0 .. cursorPosition - t.index];
			end--;
		}
	}

	// `if (1) |` - the closing paren of a statement keyword's
	// condition. Match it back to its `(` and require the keyword.
	if (end > 0 && beforeTokens[end - 1] == tok!")")
	{
		// A dangling `.` right before the `)` (`switch (r.parts[0].)`)
		// means a member access is being typed inside the condition:
		// the request belongs to the member-access path, not to the
		// statement-body position.
		if (end >= 2 && beforeTokens[end - 2] == tok!".")
			return false;
		immutable open = skipParenReverse(beforeTokens[0 .. end],
			end - 1, tok!")", tok!"(");
		if (open == 0)
			return false;
		if (!beforeTokens[open - 1].type.among(
			tok!"if", tok!"while", tok!"for", tok!"foreach", tok!"foreach_reverse",
			tok!"catch", tok!"switch", tok!"with", tok!"synchronized",
			tok!"scope", tok!"version", tok!"debug", tok!"extern"))
			return false;
		constructStart = open;
		return true;
	}

	// `else |`, `try |`, `finally |`, `do |` - a body-introducing
	// keyword with no paren. Only with a cursor gap after the keyword:
	// an adjacent cursor keeps the keyword behavior (the keyword
	// faking below turns the keyword into an identifier and dot
	// completion offers the keyword itself, e.g. `else|` → `else`).
	if (end > 0 && beforeTokens[end - 1].type.among(
		tok!"else", tok!"try", tok!"finally", tok!"do"))
	{
		auto t = beforeTokens[end - 1];
		if (cursorPosition > t.index + str(t.type).length)
		{
			constructStart = end - 1;
			return true;
		}
	}

	return false;
}

/**
 * Whether the cursor is at the operand position of a cast expression
 * (`cast(bool) |`): the tokens end with a balanced `cast(...)` whose
 * closing paren is the last token. The cast applies to a following
 * expression, which getExpression strips - leaving an empty
 * expression no dispatch case handles.
 */
private bool isCastOperandPosition(T)(T beforeTokens)
{
	if (beforeTokens.empty || beforeTokens[$ - 1] != tok!")")
		return false;
	// Match the trailing `)` back to its `(` and require `cast` before it.
	size_t open = beforeTokens.skipParenReverse(
		beforeTokens.length - 1, tok!")", tok!"(");
	return open >= 2 && beforeTokens[open - 1] == tok!"cast";
}

/**
 * Whether the token type is a binary operator after which an operand
 * is expected (`==`, `+`, `<`, `&&`, ...). Assignment-like operators
 * (`=`, `+=`) are excluded: `= |` is handled by the fresh-statement
 * path of dotCompletion.
 */
private bool isBinaryOperator(IdType type)
{
	switch (type)
	{
	case tok!"==":
	case tok!"!=":
	case tok!"<":
	case tok!">":
	case tok!"<=":
	case tok!">=":
	case tok!"+":
	case tok!"-":
	case tok!"*":
	case tok!"/":
	case tok!"%":
	case tok!"&":
	case tok!"|":
	case tok!"^":
	case tok!"&&":
	case tok!"||":
	case tok!"<<":
	case tok!">>":
	case tok!">>>":
	case tok!"~":
	case tok!"is":
		return true;
	default:
		return false;
	}
}

/**
 * Whether the cursor is at the type-comparison position of an is
 * expression: right after the `==` inside `is(...)` (`is(T == |`),
 * possibly with a partial comparison keyword typed (`is(T == str|`).
 * Returns the partial ("" when nothing is typed) via `partial`.
 */
private bool isTypeComparisonPosition(T)(T beforeTokens,
	size_t cursorPosition, out string partial)
{
	partial = "";
	// Skip the partial comparison keyword directly before the cursor
	// (`is(T == str|`): an identifier or keyword token.
	size_t end = beforeTokens.length;
	if (end > 0
		&& (beforeTokens[end - 1] == tok!"identifier"
			|| isKeyword(beforeTokens[end - 1].type)))
	{
		auto t = beforeTokens[end - 1];
		// A partial only when the cursor is ON the token; a gap means
		// the word is complete.
		if (cursorPosition > t.index + t.text.length)
			return false;
		partial = t == tok!"identifier"
			? t.text[0 .. cursorPosition - t.index]
			: str(t.type)[0 .. min(cursorPosition - t.index, str(t.type).length)];
		end--;
	}
	// The `==` of the comparison.
	if (end == 0 || beforeTokens[end - 1] != tok!"==")
		return false;
	// Walk back over the compared type (identifiers, basic types,
	// dots, template `!`, type-constructor keywords and their parens)
	// to the `is` keyword.
	size_t i = end - 1;
	while (i > 0)
	{
		switch (beforeTokens[i - 1].type)
		{
		case tok!"identifier":
		case tok!".":
		case tok!"!":
		case tok!"const":
		case tok!"immutable":
		case tok!"shared":
		case tok!"inout":
			i--;
			break;
		case tok!")":
			// `const(T)` of a type constructor: skipParenReverse from
			// the `)` at i-1 lands ON its matching `(`.
			i = beforeTokens.skipParenReverse(i - 1, tok!")", tok!"(");
			if (i == size_t.max)
				return false;
			break;
		default:
			if (isBasicType(beforeTokens[i - 1].type))
				i--;
			else
				goto done;
		}
	}
done:
	// The walk stops at the `(` of `is(`; the `is` keyword sits right
	// before it.
	if (i > 0 && beforeTokens[i - 1] == tok!"(")
		i--;
	return i > 0 && beforeTokens[i - 1] == tok!"is";
}

/**
 * Completion for a partial identifier inside a keyword's parenthesized
 * argument list (`scope(e|`, `version(lin|`, `__traits(is|`): offers the
 * same argument list the bare `keyword(` position offers, filtered by
 * the partial. Returns false when the cursor is not in such a position.
 */
private bool keywordParenPartialCompletion(T)(T beforeTokens,
	size_t cursorPosition, ref AutocompleteResponse response)
{
	// A partial identifier directly preceded by the keyword's `(`. The
	// partial can itself be a keyword (`pragma(in|`, `__traits(is|`):
	// `in` and `is` lex as keywords, not identifiers.
	if (beforeTokens.length < 3
		|| beforeTokens[$ - 2] != tok!"("
		|| !(beforeTokens[$ - 1] == tok!"identifier" || isKeyword(beforeTokens[$ - 1].type)))
		return false;
	// The partial only when the cursor is ON the token (mid-word or
	// adjacent); a gap means the word is complete.
	auto t = beforeTokens[$ - 1];
	immutable partial = t == tok!"identifier"
		? t.text[0 .. cursorPosition - t.index]
		: str(t.type)[0 .. min(cursorPosition - t.index, str(t.type).length)];
	if (cursorPosition > t.index + (t == tok!"identifier" ? t.text.length : str(t.type).length))
		return false;

	// Which keyword's argument list the cursor is in.
	immutable(ConstantCompletion)[] completions;
	switch (beforeTokens[$ - 3].type)
	{
	case tok!"scope":
		completions = scopes;
		break;
	case tok!"version":
		completions = predefinedVersions;
		break;
	case tok!"extern":
		completions = linkages;
		break;
	case tok!"pragma":
		completions = pragmas;
		break;
	case tok!"__traits":
		completions = traits;
		break;
	default:
		return false;
	}

	response.completionType = CompletionType.identifiers;
	foreach (completion; completions)
	{
		if (partial.empty || completion.identifier.startsWith(partial))
			response.completions ~= AutocompleteResponse.Completion(
				completion.identifier,
				CompletionKind.keyword,
				null, null, 0, // definition, symbol path+location
				completion.ddoc
			);
	}
	return true;
}
/**
 * Hinting what the user expects for calltip completion
 * Params:
 *   beforeTokens = tokens before the cursor
 * Returns: calltipHint based of beforeTokens
 */
CalltipHint getCalltipHint(T)(T beforeTokens, out size_t parenIndex)
{
	if (beforeTokens.length < 2)
	{
		return CalltipHint.none;
	}

	parenIndex = beforeTokens.length;
	// evaluate at comma case
	if (beforeTokens.isComma)
	{
		// A comma inside a selective import (`import std.math: abs, `)
		// separates import binds, not call arguments, the calltip walk
		// below would scan back past the `:` and resolve the module name
		// as an expression, yielding no completions. Import completion
		// must handle it instead.
		if (determineImportKind(beforeTokens) != ImportKind.neither)
			return CalltipHint.none;

		size_t tmp = beforeTokens.goBackToOpenParen;
		if(tmp == size_t.max){
			return CalltipHint.regularArguments;
		}
		parenIndex = tmp;

		// check if we are actually a "!("
		if (beforeTokens[0 .. parenIndex].isTemplateBangParen)
		{
			return CalltipHint.templateArguments;
		}
		else if (beforeTokens[0 .. parenIndex].isIndexOperator)
		{
			// we are inside `a[foo, bar]`, which is definitely a custom opIndex
			return CalltipHint.indexOperator;
		}
		return CalltipHint.regularArguments;
	}

	if (beforeTokens.isIndexOperator)
	{
		return CalltipHint.indexOperator;
	}
	else if (beforeTokens.isTemplateBang || beforeTokens.isTemplateBangParen)
	{
		return CalltipHint.templateArguments;
	}
	else if (beforeTokens.isOpenParen || beforeTokens.isOpenSquareBracket)
	{
		// open square bracket for literals: `foo([`
		return CalltipHint.regularArguments;
	}

	return CalltipHint.none;
}

/**
 * Scans backwards from the end of `tokens` for the innermost unmatched
 * opener of the given kind. Returns its index, or `size_t.max` when
 * there is none (the cursor is not inside such a block).
 */
private size_t innermostUnclosedOpener(T)(T tokens, IdType open, IdType close)
{
	int depth = 0;
	size_t i = tokens.length;
	while (i-- > 0)
	{
		if (tokens[i].type == open)
		{
			if (depth == 0)
				return i;
			depth--;
		}
		else if (tokens[i].type == close)
			depth++;
	}
	return size_t.max;
}

/**
 * Collects the argument names already used in the call whose opening
 * paren is at index `parenIndex` (the paren itself): `name:` at paren
 * depth 1 (directly inside the call's parens). `:`s of nested calls,
 * struct initializers and slices live at deeper nesting and are
 * skipped.
 */
private string[] collectUsedArgumentNames(T)(T tokens, size_t parenIndex)
{
	string[] used;
	int parenDepth = 0;
	int braceDepth = 0;
	int bracketDepth = 0;
	foreach (size_t j; parenIndex .. tokens.length)
	{
		switch (tokens[j].type)
		{
		case tok!"(":
			parenDepth++;
			break;
		case tok!")":
			parenDepth--;
			break;
		case tok!"{":
			braceDepth++;
			break;
		case tok!"}":
			braceDepth--;
			break;
		case tok!"[":
			bracketDepth++;
			break;
		case tok!"]":
			bracketDepth--;
			break;
		case tok!":":
			if (parenDepth == 1 && braceDepth == 0 && bracketDepth == 0
				&& j > parenIndex && tokens[j - 1] == tok!"identifier")
				used ~= tokens[j - 1].text;
			break;
		default:
			break;
		}
	}
	return used;
}

/**
 * Collects the field names already initialized in the initializer whose
 * opening brace is at index `open`: `name:` at brace depth 0 relative
 * to that brace. `:`s of nested initializers and slices are skipped.
 */
private string[] collectUsedInitializerNames(T)(T tokens, size_t open)
{
	string[] used;
	int braceDepth = 0;
	int bracketDepth = 0;
	foreach (size_t j; open + 1 .. tokens.length)
	{
		switch (tokens[j].type)
		{
		case tok!"{":
			braceDepth++;
			break;
		case tok!"}":
			braceDepth--;
			break;
		case tok!"[":
			bracketDepth++;
			break;
		case tok!"]":
			bracketDepth--;
			break;
		case tok!":":
			if (braceDepth == 0 && bracketDepth == 0 && j > open + 1
				&& tokens[j - 1] == tok!"identifier")
				used ~= tokens[j - 1].text;
			break;
		default:
			break;
		}
	}
	return used;
}

/**
 * Completion for named arguments inside a function call
 * (`foo(|`, `foo(al|`, `foo(alpha: 1, be|`). Fills `response` and
 * returns true when the cursor is at an argument-name position of a
 * call whose callee's parameters could be resolved; returns false
 * (response untouched) otherwise, letting the regular completion
 * paths run.
 *
 * Fires both on a partial identifier and right after `(`/`,` (empty
 * partial): the signature widget comes from the client's own
 * signatureHelp trigger, so the completion request can always return
 * the parameter names. After `name:` the user is typing a value
 * (scope symbols apply).
 */
private bool namedArgumentCompletion(T)(T beforeTokens,
	const(Token)[] tokenArray, size_t cursorPosition, ref ModuleCache moduleCache,
	ref AutocompleteResponse response, bool allowBareParen = false)
{
	// A partial identifier preceded by `(` or `,`, or nothing typed yet
	// (LSP completion only).
	string partial;
	if (beforeTokens.empty)
		return false;
	if (beforeTokens[$ - 1] == tok!"identifier"
		&& beforeTokens.length >= 2
		&& beforeTokens[$ - 2].type.among(tok!"(", tok!","))
	{
		auto t = beforeTokens[$ - 1];
		if (cursorPosition >= t.index
			&& cursorPosition - t.index <= t.text.length)
			partial = t.text[0 .. cursorPosition - t.index];
		beforeTokens = beforeTokens[0 .. $ - 1];
	}
	else if (!allowBareParen
		|| !beforeTokens[$ - 1].type.among(tok!"(", tok!","))
		return false;

	// The call's opening paren (goBackToOpenParen returns the index
	// AFTER the `(`).
	size_t parenIndex = beforeTokens.goBackToOpenParen;
	if (parenIndex == size_t.max)
		return false;

	// The callee expression: everything before the `(`. getExpression
	// already drops a leading `new` of a construction.
	auto calleeExpr = getExpression(beforeTokens[0 .. parenIndex - 1]);
	if (calleeExpr.empty)
		return false;

	// Collect the parameter symbols of the callee (all overloads: the
	// user may be calling any of them).
	RollbackAllocator rba;
	ScopeSymbolPair pair = generateAutocompleteTrees(tokenArray, &rba,
		cursorPosition, moduleCache);
	scope(exit) pair.destroy();

	auto symbols = getSymbolsByTokenChain(pair.scope_, calleeExpr,
		cursorPosition, CompletionType.calltips);
	DSymbol*[] params;
	foreach (sym; symbols)
	{
		if (sym.kind != CompletionKind.functionName)
			continue;
		foreach (param; sym.functionParameters)
		{
			if (param.name !is null && param.name.length > 0
				&& !params.canFind!(a => a.name.data == param.name.data))
				params ~= param;
		}
	}
	// A struct/class type called like a function (`Person(name: ...)`)
	// names its constructor's parameters.
	if (params.empty)
	{
		foreach (sym; symbols)
		{
			if (sym.kind != CompletionKind.structName
				&& sym.kind != CompletionKind.className)
				continue;
			foreach (ctor; sym.getPartsByName(CONSTRUCTOR_SYMBOL_NAME))
				foreach (param; ctor.functionParameters)
				{
					if (param.name !is null && param.name.length > 0
						&& !params.canFind!(a => a.name.data == param.name.data))
						params ~= param;
				}
		}
	}
	// A struct without an explicit constructor has an implicit one whose
	// parameters are the instance fields (the same set the generated
	// `this(...)` calltip shows).
	if (params.empty)
	{
		foreach (sym; symbols)
		{
			if (sym.kind != CompletionKind.structName)
				continue;
			foreach (field; sym.opSlice())
			{
				if (field.isAggregateField && field.name !is null
					&& field.name.length > 0
					&& !params.canFind!(a => a.name.data == field.name.data))
					params ~= field;
			}
		}
	}
	if (params.empty)
		return false;

	string[] usedNames = collectUsedArgumentNames(beforeTokens, parenIndex - 1);

	response.completionType = CompletionType.identifiers;
	foreach (param; params)
	{
		if (partial.length
			&& !toUpper(param.name.data).startsWith(toUpper(partial)))
			continue;
		if (usedNames.canFind(param.name.data))
			continue;
		auto completion = makeSymbolCompletionInfo(param,
			CompletionKind.variableName);
		// Committing the argument name produces a `name: ` argument so
		// the cursor lands ready for the value.
		completion.insertSuffix = ": ";
		response.completions ~= completion;
	}
	return true;
}

/**
 * Whether the tokens left of the `=` at index `i` form the tail of a
 * variable declaration (`Type name =`), as opposed to an assignment
 * expression (`expr =`). Walks left over the declared name, the type
 * tokens and storage classes; a declaration is found when the walk is
 * stopped by a statement/declaration boundary or the beginning of the
 * file.
 */
private bool isDeclarationEquals(T)(T tokens, size_t i)
{
	while (i > 0)
	{
		switch (tokens[i - 1].type)
		{
		case tok!"identifier":
		case tok!".":
		case tok!"*":
		case tok!"]":
		case tok!")":
		case tok!"const":
		case tok!"immutable":
		case tok!"scope":
		case tok!"auto":
		case tok!"static":
		case tok!"__gshared":
		case tok!"enum":
		case tok!"inout":
		case tok!"shared":
			i--;
			break;
		case tok!"[":
			// array suffix of the type: skip the balanced [ ... ]
			i = tokens.skipParenReverse(i - 1, tok!"[", tok!"]");
			break;
		case tok!"(":
			// template instance suffix `Foo!(...)`: skip the balanced
			// ( ... )
			i = tokens.skipParenReverse(i - 1, tok!"(", tok!")");
			break;
		case tok!",":
			// `Person p = { ... }, q = { ... }` - a previous declarator
			// in the same declaration. Keep walking.
			i--;
			break;
		default:
			// A `;`, `{`, `}` of an enclosing statement, an operator, ...
			// is the boundary of the declaration.
			return true;
		}
	}
	return true;
}

/**
 * Resolves the aggregate whose fields are being initialized in the
 * struct initializer whose opening brace is at index `open`. Returns
 * null when the aggregate cannot be resolved.
 *
 * The type is deduced from the tokens before the `{`:
 *   - `Type name = {` - a variable declaration with initializer
 *   - `field: {` - a nested initializer for an aggregate field
 *
 * The symbols of `pair` (the caller's autocomplete trees) must outlive
 * the returned symbol: it points into that tree.
 */
private DSymbol* structInitializerAggregate(T)(T beforeTokens, size_t open,
	Scope* completionScope, size_t cursorPosition)
{
	// `field: {` - nested initializer: the aggregate is the type of the
	// field `field` of the aggregate initialized by the ENCLOSING
	// initializer.
	if (open >= 2 && beforeTokens[open - 1] == tok!":"
		&& beforeTokens[open - 2] == tok!"identifier")
	{
		size_t outerOpen = innermostUnclosedOpener(
			beforeTokens[0 .. open], tok!"{", tok!"}");
		if (outerOpen == size_t.max)
			return null;
		auto outer = structInitializerAggregate(beforeTokens, outerOpen,
			completionScope, cursorPosition);
		if (outer is null)
			return null;
		immutable fieldName = beforeTokens[open - 2].text;
		foreach (field; outer.opSlice())
		{
			if (field.name == fieldName && field.type !is null)
			{
				auto aggregate = field.type;
				while (aggregate.kind == CompletionKind.aliasName)
				{
					if (aggregate.type is null || aggregate.type is aggregate)
						return null;
					aggregate = aggregate.type;
				}
				return aggregate;
			}
		}
		return null;
	}

	// `Type name = {` - a declaration. The type chain is the tokens
	// between the declaration boundary and the declared name.
	if (open >= 3 && beforeTokens[open - 1] == tok!"="
		&& beforeTokens[open - 2] == tok!"identifier")
	{
		if (!isDeclarationEquals(beforeTokens, open - 1))
			return null;

		// Walk left from the name to the declaration start; the type
		// chain is then [start .. nameIndex).
		size_t nameIndex = open - 2;
		size_t start = nameIndex;
		while (start > 0)
		{
			switch (beforeTokens[start - 1].type)
			{
			case tok!"identifier":
			case tok!".":
			case tok!"*":
			case tok!"]":
			case tok!")":
			case tok!"const":
			case tok!"immutable":
			case tok!"scope":
			case tok!"auto":
			case tok!"static":
			case tok!"__gshared":
			case tok!"enum":
			case tok!"inout":
			case tok!"shared":
				start--;
				break;
			case tok!"[":
				start = beforeTokens.skipParenReverse(start - 1,
					tok!"[", tok!"]");
				break;
			case tok!"(":
				start = beforeTokens.skipParenReverse(start - 1,
					tok!"(", tok!")");
				break;
			default:
				goto done;
			}
		}
	done:
		if (start == nameIndex)
			return null;
		auto typeExpr = beforeTokens[start .. nameIndex];
		// Drop storage classes/attributes from the head of the chain.
		while (!typeExpr.empty && typeExpr[0].type.among(
			tok!"const", tok!"immutable", tok!"scope", tok!"auto",
			tok!"static", tok!"__gshared", tok!"enum", tok!"inout",
			tok!"shared"))
			typeExpr = typeExpr[1 .. $];
		if (typeExpr.empty)
			return null;

		// Location semantics: the last chain element is kept as the
		// symbol itself (the aggregate), not swapped with its type.
		auto symbols = getSymbolsByTokenChain(completionScope, typeExpr,
			cursorPosition, CompletionType.location);
		if (symbols.length == 0)
			return null;
		auto aggregate = symbols[0];
		while (aggregate.kind == CompletionKind.aliasName)
		{
			if (aggregate.type is null || aggregate.type is aggregate)
				return null;
			aggregate = aggregate.type;
		}
		if (aggregate.kind != CompletionKind.structName
			&& aggregate.kind != CompletionKind.unionName)
			return null;
		return aggregate;
	}

	return null;
}

/**
 * Completion for the field names inside a struct initializer
 * (`Person p = { na|`, `Person p = { name: "A", |`). Fills `response`
 * and returns true when the cursor is at a field-name position of a
 * struct initializer whose aggregate could be resolved; returns false
 * (response untouched) otherwise, letting the regular completion paths
 * run.
 *
 * Fires right after the initializer's `{`, after a `,` separating
 * members, and on a partial identifier preceded by `{` or `,`. The
 * cursor after `name:` (a value position) is left to the regular paths.
 */
private bool structInitializerCompletion(T)(T beforeTokens,
	const(Token)[] tokenArray, size_t cursorPosition, ref ModuleCache moduleCache,
	ref AutocompleteResponse response)
{
	// The cursor must be inside a `{ ... }` initializer.
	size_t open = innermostUnclosedOpener(beforeTokens, tok!"{", tok!"}");
	if (open == size_t.max)
		return false;

	// A function literal `auto f = { ... }` or a statement block is not
	// an initializer; only `= {` and `: {` forms are.
	if (open == 0 || !beforeTokens[open - 1].type.among(tok!"=", tok!":"))
		return false;

	string partial;
	if (beforeTokens[$ - 1] == tok!"identifier")
	{
		// The partial must be inside the initializer (after its `{`).
		if (beforeTokens.length - 1 <= open)
			return false;
		auto t = beforeTokens[$ - 1];
		if (cursorPosition >= t.index
			&& cursorPosition - t.index <= t.text.length)
			partial = t.text[0 .. cursorPosition - t.index];
		// The partial identifier must be at a field-name position:
		// preceded by `{` or `,` (not by `:` - that is a value).
		if (beforeTokens.length >= 2
			&& !beforeTokens[$ - 2].type.among(tok!"{", tok!","))
			return false;
		beforeTokens = beforeTokens[0 .. $ - 1];
	}
	else if (!beforeTokens[$ - 1].type.among(tok!"{", tok!","))
		return false;

	// The autocomplete trees must outlive the field symbols offered in
	// the response, so the pair is created here and passed down.
	RollbackAllocator rba;
	ScopeSymbolPair pair = generateAutocompleteTrees(tokenArray, &rba,
		cursorPosition, moduleCache);
	scope(exit) pair.destroy();

	auto aggregate = structInitializerAggregate(beforeTokens, open,
		pair.scope_, cursorPosition);
	if (aggregate is null)
		return false;

	// Instance fields only: static/__gshared/enum members have no
	// per-instance storage and cannot be initialized here.
	auto fields = aggregate.opSlice().filter!(a => a.isAggregateField).array;
	if (fields.empty)
		return false;

	string[] usedNames = collectUsedInitializerNames(beforeTokens, open);

	response.completionType = CompletionType.identifiers;
	foreach (field; fields)
	{
		if (partial.length
			&& !toUpper(field.name.data).startsWith(toUpper(partial)))
			continue;
		if (usedNames.canFind(field.name.data))
			continue;
		auto completion = makeSymbolCompletionInfo(field,
			CompletionKind.memberVariableName);
		// Committing the field name produces a `name: ` member so the
		// cursor lands ready for the value.
		completion.insertSuffix = ": ";
		response.completions ~= completion;
	}
	return true;
}

/**
 * Fills the response with the @-spelled attributes matching the partial
 * identifier typed after an `@` (e.g. `@no` -> `@nogc`).
 *
 * Params:
 *     partial = the partial identifier typed after the `@`, or null
 *     response = the response to fill
 */
private void setAtAttributeCompletions(ref AutocompleteResponse response, string partial)
{
	response.completionType = CompletionType.identifiers;
	foreach (completion; atAttributes)
	{
		if (partial is null || completion.identifier[1 .. $].startsWith(partial))
			response.completions ~= AutocompleteResponse.Completion(
				completion.identifier,
				CompletionKind.keyword,
				null, null, 0, // definition, symbol path+location
				completion.ddoc
			);
	}
}

/**
 * Completion for the @-spelled function attributes (`@nogc`, `@safe`, ...).
 *
 * Matches when the token before the cursor is an `@` (nothing typed yet:
 * `@|`) or an identifier/keyword directly following an `@` (a partial:
 * `@no|`). Fills `response` and returns true in those cases; returns false
 * otherwise (leaving `response` untouched).
 *
 * The plain (non-@) attributes like `pure`, `ref`, `scope` are NOT handled
 * here: they are ordinary keywords, so the regular scope completion already
 * offers them wherever they are valid D.
 */
private bool atAttributeCompletion(T)(T beforeTokens,
	ref AutocompleteResponse response)
{
	if (beforeTokens.empty)
		return false;

	// `@|` - nothing typed after the @ yet
	if (beforeTokens[$ - 1] == tok!"@")
	{
		setAtAttributeCompletions(response, null);
		return true;
	}

	// `@par|` - a partial identifier (or keyword, e.g. `@saf|`) after the @
	if (beforeTokens.length >= 2 && beforeTokens[$ - 2] == tok!"@"
		&& (beforeTokens[$ - 1] == tok!"identifier" || isKeyword(beforeTokens[$ - 1].type)))
	{
		// A COMPLETE attribute (`@safe`) is already typed, not a partial:
		// fall through so the function-attribute position logic below can
		// offer every attribute (the user may type more after it).
		if (atAttributes.canFind!(a => a.identifier[1 .. $] == beforeTokens[$ - 1].text))
			return false;
		setAtAttributeCompletions(response, beforeTokens[$ - 1].text);
		return true;
	}

	return false;
}

/**
 * Fills the response with the function attributes valid after a
 * parameter list (`pure`, `nothrow`, `@safe`, ...), filtered by the
 * partial identifier the user typed (if any).
 *
 * The @-spelled attributes are matched against their name without the
 * `@` so that typing `no` finds both `nothrow` and `@nogc`.
 */
private void setFunctionAttributeCompletions(ref AutocompleteResponse response,
	string partial, bool isMethod)
{
	response.completionType = CompletionType.identifiers;
	foreach (completion; functionAttributes)
	{
		if (partial is null || completion.identifier.startsWith(partial))
			response.completions ~= AutocompleteResponse.Completion(
				completion.identifier,
				CompletionKind.keyword,
				null, null, 0, // definition, symbol path+location
				completion.ddoc
			);
	}
	// `const`/`immutable`/`inout`/`shared` are only valid on methods -
	// a free function cannot be `const`.
	if (isMethod)
	{
		foreach (completion; methodAttributes)
		{
			if (partial is null || completion.identifier.startsWith(partial))
				response.completions ~= AutocompleteResponse.Completion(
					completion.identifier,
					CompletionKind.keyword,
					null, null, 0, // definition, symbol path+location
					completion.ddoc
				);
		}
	}
	foreach (completion; atAttributes)
	{
		if (partial is null || completion.identifier[1 .. $].startsWith(partial))
			response.completions ~= AutocompleteResponse.Completion(
				completion.identifier,
				CompletionKind.keyword,
				null, null, 0, // definition, symbol path+location
				completion.ddoc
			);
	}
}

/**
 * Fills the response with the attributes that can START a declaration
 * (`pure`, `static`, `@safe`, ...), filtered by the partial identifier
 * the user typed (if any).
 *
 * The @-spelled attributes are matched against their name without the
 * `@` so that typing `no` finds both `nothrow` and `@nogc`.
 */
private void setDeclarationAttributeCompletions(ref AutocompleteResponse response,
	string partial)
{
	foreach (completion; declarationAttributes)
	{
		if (partial is null || completion.identifier.startsWith(partial))
			response.completions ~= AutocompleteResponse.Completion(
				completion.identifier,
				CompletionKind.keyword,
				null, null, 0, // definition, symbol path+location
				completion.ddoc
			);
	}
	foreach (completion; atAttributes)
	{
		if (partial is null || completion.identifier[1 .. $].startsWith(partial))
			response.completions ~= AutocompleteResponse.Completion(
				completion.identifier,
				CompletionKind.keyword,
				null, null, 0, // definition, symbol path+location
				completion.ddoc
			);
	}
}

/**
 * Whether `beforeTokens` (the tokens before a partial identifier that
 * was already popped) ends at a position where a declaration - and
 * therefore a declaration attribute - can start: after `;`, `{`, `}`,
 * after another attribute keyword, after a known `@`-attribute, or at
 * the very beginning of the file.
 *
 * `tokenArray` and `partial` distinguish the true beginning of the file
 * from the UDA-expression trimming in `complete()`: after `@UDA F|` the
 * popped tokens are empty too, but the file does not start with `F`.
 */
private bool isDeclarationAttributeStart(T)(T beforeTokens,
	const(Token)[] tokenArray, string partial)
{
	if (beforeTokens.empty)
	{
		return tokenArray.length > 0 && tokenArray[0] == tok!"identifier"
			&& tokenArray[0].text == partial;
	}
	// `@safe pu|` - a known @-attribute (a user-defined UDA like `@UDA F`
	// is a declaration name instead, and must not match)
	if (beforeTokens.length >= 2 && beforeTokens[$ - 2] == tok!"@"
		&& beforeTokens[$ - 1] == tok!"identifier")
	{
		switch (beforeTokens[$ - 1].text)
		{
		case "safe": case "nogc": case "trusted": case "system":
		case "property": case "disable": case "live":
			return true;
		default:
			return false;
		}
	}
	switch (beforeTokens[$ - 1].type)
	{
	case tok!";":
	case tok!"{":
	case tok!"}":
		return true;
	// Attributes stack: `pure nothrow void f()`.
	case tok!"abstract":
	case tok!"auto":
	case tok!"const":
	case tok!"final":
	case tok!"immutable":
	case tok!"inout":
	case tok!"nothrow":
	case tok!"override":
	case tok!"pure":
	case tok!"ref":
	case tok!"scope":
	case tok!"shared":
	case tok!"static":
	case tok!"synchronized":
	case tok!"__gshared":
		return true;
	default:
		return false;
	}
}

/**
 * Whether the cursor is at a position where a statement can start:
 * after a statement boundary (`;`, `{`, `}`) or at the beginning of
 * the file.
 */
private bool isStatementStart(T)(T beforeTokens, const(Token)[] tokenArray)
{
	if (beforeTokens.empty)
		return tokenArray.length > 0;
	switch (beforeTokens[$ - 1].type)
	{
	case tok!";":
	case tok!"{":
	case tok!"}":
		return true;
	default:
		return false;
	}
}

/**
 * Fills the response with the statement-start keywords (and the local
 * declaration keywords, which can start a statement too) matching the
 * partial.
 */
private void setStatementKeywordCompletions(ref AutocompleteResponse response,
	string partial)
{
	foreach (completion; statementKeywords ~ declarationKeywords)
	{
		if (partial is null || completion.identifier.startsWith(partial))
		{
			auto item = AutocompleteResponse.Completion(
				completion.identifier,
				CompletionKind.keyword,
				null, null, 0, // definition, symbol path+location
				completion.ddoc
			);
			item.snippet = completion.snippet;
			response.completions ~= item;
		}
	}
}

/**
 * Fills the response with the storage classes that can start a function
 * parameter (`ref`, `scope`, `in`, `out`, ...), filtered by the partial
 * identifier the user typed (if any).
 */
private void setParameterStorageClassCompletions(ref AutocompleteResponse response,
	string partial)
{
	response.completionType = CompletionType.identifiers;
	foreach (completion; parameterStorageClasses)
	{
		if (partial is null || completion.identifier.startsWith(partial))
			response.completions ~= AutocompleteResponse.Completion(
				completion.identifier,
				CompletionKind.keyword,
				null, null, 0, // definition, symbol path+location
				completion.ddoc
			);
	}
}

/**
 * Completion for the case-label values of a switch statement
 * (`case |`, `case re|`): offers the switch condition's enum members,
 * filtered by the partial and by the members already used in earlier
 * case labels. Returns false when the cursor is not at a case-value
 * position or the condition is not an enum.
 */
private bool switchCaseCompletion(T)(T beforeTokens,
	const(Token)[] tokenArray, size_t cursorPosition, ref ModuleCache moduleCache,
	ref AutocompleteResponse response)
{
	string partial;
	if (beforeTokens.empty)
		return false;
	if (beforeTokens[$ - 1] == tok!"case")
	{
	}
	else if (beforeTokens[$ - 1] == tok!"identifier"
		&& beforeTokens.length >= 2
		&& beforeTokens[$ - 2] == tok!"case")
	{
		auto t = beforeTokens[$ - 1];
		if (cursorPosition >= t.index
			&& cursorPosition - t.index <= t.text.length)
			partial = t.text[0 .. cursorPosition - t.index];
		beforeTokens = beforeTokens[0 .. $ - 1];
	}
	else
		return false;

	// The enclosing switch: the innermost unclosed `{` must be the switch
	// body, preceded by the condition's parens and the `switch` keyword.
	size_t body = innermostUnclosedOpener(beforeTokens, tok!"{", tok!"}");
	if (body == size_t.max || body < 2)
		return false;
	if (beforeTokens[body - 1] != tok!")")
		return false;
	size_t condEnd = body - 1;
	size_t condStart = beforeTokens.skipParenReverse(condEnd, tok!")", tok!"(");
	if (condStart == size_t.max || condStart == 0)
		return false;
	if (beforeTokens[condStart - 1] == tok!"switch")
	{
	}
	else if (beforeTokens[condStart - 1] == tok!"final"
		&& condStart >= 2 && beforeTokens[condStart - 2] == tok!"switch")
	{
	}
	else
		return false;

	// Members already used in earlier case labels (the last identifier
	// before the `:`, so qualified references count too).
	string[] usedNames;
	{
		size_t j = body + 1;
		while (j < beforeTokens.length)
		{
			if (beforeTokens[j] == tok!"case")
			{
				size_t k = j + 1;
				string lastName;
				while (k < beforeTokens.length
					&& beforeTokens[k] != tok!":"
					&& beforeTokens[k] != tok!"case")
				{
					if (beforeTokens[k] == tok!"identifier")
						lastName = beforeTokens[k].text;
					k++;
				}
				if (lastName.length)
					usedNames ~= lastName;
				j = k;
			}
			else
				j++;
		}
	}

	// Resolve the condition's type (identifiers semantics swap the
	// condition variable with its type).
	auto condTokens = beforeTokens[condStart + 1 .. condEnd];
	if (condTokens.empty)
		return false;

	RollbackAllocator rba;
	ScopeSymbolPair pair = generateAutocompleteTrees(tokenArray, &rba,
		cursorPosition, moduleCache);
	scope(exit) pair.destroy();

	auto symbols = getSymbolsByTokenChain(pair.scope_, condTokens,
		cursorPosition, CompletionType.identifiers);
	if (symbols.length == 0)
		return false;

	// Follow aliases to the underlying enum.
	auto enumSymbol = symbols[0];
	while (enumSymbol.kind == CompletionKind.aliasName)
	{
		if (enumSymbol.type is null || enumSymbol.type is enumSymbol)
			return false;
		enumSymbol = enumSymbol.type;
	}
	if (enumSymbol.kind != CompletionKind.enumName)
		return false;

	response.completionType = CompletionType.identifiers;
	foreach (member; enumSymbol.opSlice())
	{
		if (member.kind != CompletionKind.enumMember)
			continue;
		if (member.name is null || member.name.length == 0)
			continue;
		if (partial.length
			&& !toUpper(member.name.data).startsWith(toUpper(partial)))
			continue;
		if (usedNames.canFind(member.name.data))
			continue;
		response.completions ~= makeSymbolCompletionInfo(member,
			CompletionKind.enumMember);
	}
	return true;
}

/**
 * Whether the cursor sits inside the parameter list of a function
 * DECLARATION being typed: after the opening `(` (`void foo(|`), after a
 * comma separating parameters (`void foo(int a, |`), or after a storage
 * class already typed (`void foo(ref |`).
 *
 * The check walks back from the cursor over storage classes and
 * identifiers (a partially typed parameter), matches the unclosed `(`,
 * and requires the token before the `(` to be the declared name and the
 * token before THAT to be part of a declaration (a type or another
 * attribute). This excludes call expressions (`= foo(|`, `foo(|;`),
 * where the name is preceded by `=`, `(`, `;`, `{`, `.` etc., and whose
 * calltips must keep working.
 */
private bool isParameterListPosition(T)(T beforeTokens)
{
	if (beforeTokens.empty)
		return false;

	// The partial identifier being typed, if any.
	size_t end = beforeTokens.length;
	if (beforeTokens[end - 1] == tok!"identifier")
		end--;

	// Walk back over the parameter prefix the user may already have
	// typed: storage classes (`ref scope |`), type identifiers
	// (`const int |`) and earlier parameters separated by commas
	// (`int a, ref int b, |`), so `void foo(ref |` and
	// `void foo(int a, i|` are still recognized.
	while (end > 0)
	{
		if (beforeTokens[end - 1].type.among(tok!"const", tok!"immutable",
			tok!"in", tok!"inout", tok!"lazy", tok!"out", tok!"ref",
			tok!"return", tok!"scope", tok!"shared", tok!"auto",
			tok!"identifier", tok!"int", tok!"uint", tok!"long",
			tok!"ulong", tok!"char", tok!"wchar", tok!"dchar",
			tok!"bool", tok!"byte", tok!"ubyte", tok!"short",
			tok!"ushort", tok!"cent", tok!"ucent", tok!"float",
			tok!"ifloat", tok!"cfloat", tok!"idouble", tok!"cdouble",
			tok!"double", tok!"real", tok!"ireal", tok!"creal",
			tok!",", tok!"[", tok!"]", tok!"*"))
			end--;
		else
			break;
	}

	// The parameter list must start here.
	if (end == 0 || beforeTokens[end - 1] != tok!"(")
		return false;

	// Match any template parameter lists back (`void foo(T)(`): the name
	// sits before the outermost `(`. `end - 1` is the index of the `(`,
	// so start the walk at the token before it.
	size_t nameEnd = end - 1;
	while (nameEnd > 0 && beforeTokens[nameEnd - 1] == tok!")")
	{
		immutable open = skipParenReverse(beforeTokens[0 .. nameEnd],
			nameEnd - 1, tok!")", tok!"(");
		if (open == 0)
			return false;
		nameEnd = open;
	}
	if (nameEnd == 0)
		return false;

	// The token before the `(` is the declared name.
	const name = beforeTokens[nameEnd - 1];
	if (name != tok!"identifier" && name != tok!"this")
		return false;

	if (nameEnd < 2)
		return false;
	const before = beforeTokens[nameEnd - 2];
	if (name == tok!"this")
	{
		// A constructor DECLARATION sits at the aggregate member level; a
		// delegating constructor CALL (`this() { this(`, `super(); this(`)
		// sits inside a function body. They are lexically identical up to
		// the enclosing block, so require the innermost enclosing `{` to
		// open an aggregate body.
		return enclosingBlockIsAggregate(beforeTokens[0 .. nameEnd - 1]);
	}
	// A declaration has a return type (or another attribute) before the
	// name; a call expression has `=`, `(`, `;`, `{`, `.`, `!` ... instead.
	return before == tok!"identifier" || isBasicType(before.type)
		|| before.type.among(tok!"*", tok!"]", tok!"auto", tok!"static",
			tok!"pure", tok!"nothrow", tok!"const", tok!"immutable",
			tok!"shared", tok!"inout", tok!"ref", tok!"scope",
			tok!"synchronized", tok!"override", tok!"final", tok!"abstract");
}

/**
 * Whether the cursor sits in a function attribute position: after the
 * parameter list of a function declaration (`void foo() | {`), possibly
 * with a partial identifier (`void foo() pu|`) or already-typed
 * attributes (`void foo() pure no|`) between the `)` and the cursor.
 *
 * The check walks back from the cursor over any attributes already
 * typed, matches the `)` to its `(`, and requires the token before the
 * `(` to be the function's name and the token before THAT to be part of
 * a declaration (a type or another attribute). This excludes call
 * expressions (`= foo() |`, `foo() |;`), where the name is preceded by
 * `=`, `(`, `;`, `{`, `.` etc.
 */
private bool isFunctionAttributePosition(T)(T beforeTokens)
{
	if (beforeTokens.empty)
		return false;

	// The partial identifier being typed, if any.
	size_t end = beforeTokens.length;
	if (beforeTokens[end - 1] == tok!"identifier")
		end--;

	// Walk back over attributes the user may already have typed so that
	// `void foo() pure no|` and `void foo() @safe |` are still recognized.
	while (end > 0)
	{
		if (beforeTokens[end - 1] == tok!"@")
			end--; // the `@` of an attribute whose name was consumed above
		else if (end >= 2 && beforeTokens[end - 2] == tok!"@")
			end -= 2; // `@` and the identifier it introduces
		else if (beforeTokens[end - 1].type.among(tok!"const", tok!"immutable",
			tok!"inout", tok!"nothrow", tok!"pure", tok!"ref", tok!"return",
			tok!"scope", tok!"shared"))
			end--;
		else
			break;
	}

	// The parameter list must end here.
	if (end == 0 || beforeTokens[end - 1] != tok!")")
		return false;

	// Match the `)` back to its `(` and skip template parameter lists
	// (`void foo(T)()`): the name sits before the outermost `(`.
	size_t nameEnd = end;
	while (nameEnd > 0 && beforeTokens[nameEnd - 1] == tok!")")
	{
		immutable open = skipParenReverse(beforeTokens[0 .. nameEnd],
			nameEnd - 1, tok!")", tok!"(");
		if (open == 0)
			return false;
		nameEnd = open;
	}
	if (nameEnd == 0)
		return false;

	// The token before the `(` is the declared name.
	const name = beforeTokens[nameEnd - 1];
	if (name != tok!"identifier" && name != tok!"this")
		return false;

	if (nameEnd < 2)
		return false;
	const before = beforeTokens[nameEnd - 2];
	if (name == tok!"this")
	{
		// Constructors and destructors are preceded by a scope boundary
		// or a type (delegating constructor calls are indistinguishable
		// lexically; suggesting attributes there is harmless).
		return before.type.among(tok!"{", tok!"}", tok!";", tok!":", tok!"~")
			|| before == tok!"identifier" || isBasicType(before.type);
	}
	// A declaration has a return type (or another attribute) before the
	// name; a call expression has `=`, `(`, `;`, `{`, `.`, `!` ... instead.
	return before == tok!"identifier" || isBasicType(before.type)
		|| before.type.among(tok!"*", tok!"]", tok!"auto", tok!"static",
			tok!"pure", tok!"nothrow", tok!"const", tok!"immutable",
			tok!"shared", tok!"inout", tok!"ref", tok!"scope",
			tok!"synchronized", tok!"override", tok!"final", tok!"abstract");
}

/**
 * Whether the innermost enclosing `{` of `beforeTokens` opens an
 * aggregate body (struct/class/interface/union), i.e. the tokens end
 * directly at the member level of an aggregate. Used to tell a
 * constructor DECLARATION (`struct S { this(`) from a delegating
 * constructor CALL inside a function body (`this() { this(`).
 *
 * Unlike `isInsideAggregate`, the walk over the tokens before the `{`
 * also skips base class lists (`class Beta : Alpha {`) and template
 * parameter lists (`class C(T) {`).
 */
private bool enclosingBlockIsAggregate(T)(T beforeTokens)
{
	// Match braces from the end: every `}` closes a `{`, the first
	// unmatched `{` is the innermost enclosing block.
	int depth = 0;
	for (size_t i = beforeTokens.length; i > 0; i--)
	{
		const tokType = beforeTokens[i - 1].type;
		if (tokType == tok!"}")
			depth++;
		else if (tokType == tok!"{")
		{
			if (depth != 0)
			{
				depth--;
				continue;
			}
			// Walk left from the `{` over the aggregate's name, template
			// parameter list and base class list: `struct S {`,
			// `class C(T) {`, `class Beta : Alpha {`, anonymous `union {`.
			size_t j = i - 1; // index of the `{`
			while (j > 0)
			{
				if (beforeTokens[j - 1] == tok!")")
				{
					immutable open = skipParenReverse(beforeTokens[0 .. j],
						j - 1, tok!")", tok!"(");
					if (open == 0)
						break;
					j = open;
				}
				else if (beforeTokens[j - 1] == tok!"identifier"
					|| beforeTokens[j - 1].type.among(tok!":", tok!",", tok!"."))
					j--;
				else
					break;
			}
			return j > 0 && beforeTokens[j - 1].type.among(
				tok!"struct", tok!"class", tok!"interface", tok!"union");
		}
	}
	return false;
}

/**
 * Whether the tokens end inside a struct/class/interface body, i.e. the
 * enclosing `{` (found by brace matching from the end) is preceded by one
 * of the aggregate keywords. Used to offer the method-only function
 * attributes (`const`, `immutable`, `inout`, `shared`) there - a free
 * function cannot be `const`.
 */
private bool isInsideAggregate(T)(T beforeTokens)
{
	// Match braces from the end: every `}` closes a `{`, the first
	// unmatched `{` is the innermost enclosing block.
	int depth = 0;
	for (size_t i = beforeTokens.length; i > 0; i--)
	{
		const tokType = beforeTokens[i - 1].type;
		if (tokType == tok!"}")
			depth++;
		else if (tokType == tok!"{")
		{
			if (depth == 0)
			{
				// Walk left from the `{` over the aggregate's name and
				// template parameter list: `struct S {`, `class C(T) {`,
				// anonymous `union {`.
				size_t j = i - 1; // index of the `{`
				if (j > 0 && beforeTokens[j - 1] == tok!")")
				{
					immutable open = skipParenReverse(beforeTokens[0 .. j],
						j - 1, tok!")", tok!"(");
					j = open;
				}
				if (j > 0 && beforeTokens[j - 1] == tok!"identifier")
					j--; // the aggregate's name
				return j > 0 && beforeTokens[j - 1].type.among(
					tok!"struct", tok!"class", tok!"interface", tok!"union");
			}
			depth--;
		}
	}
	return false;
}

/**
 * Provides autocomplete for selective imports, e.g.:
 * ---
 * import std.algorithm: balancedParens;
 * ---
 */
AutocompleteResponse importCompletion(T)(T beforeTokens, ImportKind kind,
	ref ModuleCache moduleCache)
in
{
	assert (beforeTokens.length >= 2);
}
do
{
	AutocompleteResponse response;
	// The selective-import branch below needs at least "import x:" to build a
	// module path, but the normal branch only scans back to the "import"
	// keyword, which is safe for any token count (e.g. "import h").
	if (beforeTokens.length <= 2 && kind != ImportKind.normal)
		return response;

	size_t i = beforeTokens.length - 1;

	if (kind == ImportKind.normal)
	{

		while (beforeTokens[i].type != tok!"," && beforeTokens[i].type != tok!"import"
				&& beforeTokens[i].type != tok!"=" )
			i--;
		setImportCompletions(beforeTokens[i .. $], response, moduleCache);
		return response;
	}

	loop: while (true) switch (beforeTokens[i].type)
	{
	case tok!"identifier":
	case tok!"=":
	case tok!",":
	case tok!".":
		i--;
		break;
	case tok!":":
		i--;
		while (beforeTokens[i].type == tok!"identifier" || beforeTokens[i].type == tok!".")
			i--;
		break loop;
	default:
		break loop;
	}

	size_t j = i;
	loop2: while (j <= beforeTokens.length) switch (beforeTokens[j].type)
	{
	case tok!":": break loop2;
	default: j++; break;
	}

	if (i >= j)
	{
		warning("Malformed import statement");
		return response;
	}

	immutable string path = beforeTokens[i + 1 .. j]
		.filter!(token => token.type == tok!"identifier")
		.map!(token => cast() token.text)
		.joiner(dirSeparator)
		.text();

	string resolvedLocation = moduleCache.resolveImportLocation(path);
	if (resolvedLocation is null)
	{
		warning("Could not resolve location of ", path);
		return response;
	}
	auto symbols = moduleCache.getModuleSymbol(internString(resolvedLocation));

	import containers.hashset : HashSet;
	HashSet!string h;

	void addSymbolToResponses(const(DSymbol)* sy)
	{
		auto a = DSymbol(sy.name);
		if (!builtinSymbols.contains(&a) && sy.name !is null && !h.contains(sy.name)
				&& !sy.skipOver && sy.name != CONSTRUCTOR_SYMBOL_NAME
				&& isPublicCompletionKind(sy.kind))
		{
			response.completions ~= makeSymbolCompletionInfo(sy, sy.kind);
			h.insert(sy.name);
		}
	}

	foreach (s; symbols.opSlice().filter!(a => !a.skipOver))
	{
		if (s.kind == CompletionKind.importSymbol && s.type !is null)
			foreach (sy; s.type.opSlice().filter!(a => !a.skipOver))
				addSymbolToResponses(sy);
		else
			addSymbolToResponses(s);
	}
	response.completionType = CompletionType.identifiers;
	return response;
}

/**
 * Populates the response with completion information for an import statement
 * Params:
 *     tokens = the tokens after the "import" keyword and before the cursor
 *     response = the response that should be populated
 */
void setImportCompletions(T)(T tokens, ref AutocompleteResponse response,
	ref ModuleCache cache)
{
	response.completionType = CompletionType.identifiers;
	string partial = null;
	if (tokens[$ - 1].type == tok!"identifier")
	{
		partial = tokens[$ - 1].text;
		tokens = tokens[0 .. $ - 1];
	}
	auto moduleParts = tokens.filter!(a => a.type == tok!"identifier").map!("a.text").array();
	string path = buildPath(moduleParts);

	bool found = false;

	foreach (importPath; cache.getImportPaths())
	{
		if (importPath.isFile)
		{
			if (!exists(importPath))
				continue;

			found = true;

			auto n = importPath.baseName(".d").baseName(".di");
			if (isFile(importPath) && (importPath.endsWith(".d") || importPath.endsWith(".di"))
					&& (partial is null || n.startsWith(partial)))
				response.completions ~= AutocompleteResponse.Completion(n, CompletionKind.moduleName, null, importPath, 0);
		}
		else
		{
			string p = buildPath(importPath, path);
			if (!exists(p))
				continue;

			found = true;

			try foreach (string name; dirEntries(p, SpanMode.shallow))
			{
				import std.path: baseName;
				if (name.baseName.startsWith(".#"))
					continue;

				auto n = name.baseName(".d").baseName(".di");
				if (isFile(name) && (name.endsWith(".d") || name.endsWith(".di"))
					&& (partial is null || n.startsWith(partial)))
					response.completions ~= AutocompleteResponse.Completion(n, CompletionKind.moduleName, null, name, 0);
				else if (isDir(name))
				{
					if (n[0] != '.' && (partial is null || n.startsWith(partial)))
					{
						immutable packageDPath = buildPath(name, "package.d");
						immutable packageDIPath = buildPath(name, "package.di");
						immutable packageD = exists(packageDPath);
						immutable packageDI = exists(packageDIPath);
						immutable kind = packageD || packageDI ? CompletionKind.moduleName : CompletionKind.packageName;
						immutable file = packageD ? packageDPath : packageDI ? packageDIPath : name;
						response.completions ~= AutocompleteResponse.Completion(n, kind, null, file, 0);
					}
				}
			}
			catch(FileException)
			{
				warning("Cannot access import path: ", importPath);
			}
		}
	}
	if (!found)
		warning("Could not find ", moduleParts);
}

/**
 *
 */
void setCompletions(T)(ref AutocompleteResponse response,
	Scope* completionScope, T tokens, size_t cursorPosition,
	CompletionType completionType, CalltipHint callTipHint = CalltipHint.none,
	string partial = null)
{
	// Set up front so early returns don't leave it unset.
	response.completionType = completionType;

	static void addSymToResponse(const(DSymbol)* s, ref AutocompleteResponse r, string p,
		Scope* completionScope, size_t[] circularGuard = [])
	{
		if (circularGuard.canFind(cast(size_t) s))
			return;
		foreach (sym; s.opSlice())
		{
			if (sym.name !is null && sym.name.length > 0 && isPublicCompletionKind(sym.kind)
				&& (p is null ? true : toUpper(sym.name.data).startsWith(toUpper(p)))
				&& !r.completions.canFind!((a) {
					// this filters out similar symbols
					// fast check first, only compare full definition if it matches
					bool same = a.identifier == sym.name && a.kind == sym.kind;
					if (same) {
						auto info = makeSymbolCompletionInfo(sym, sym.kind);
						if (info.definition != a.definition) same = false;
					}
					return same;
				})
				&& sym.name[0] != '*'
				&& mightBeRelevantInCompletionScope(sym, completionScope))
			{
				r.completions ~= makeSymbolCompletionInfo(sym, sym.kind);
			}
			if (sym.kind == CompletionKind.importSymbol && !sym.skipOver && sym.type !is null)
				addSymToResponse(sym.type, r, p, completionScope, circularGuard ~ (cast(size_t) s));
		}
	}

	// Handle the simple case where we get all symbols in scope and filter it
	// based on the currently entered text.
	if (partial !is null && tokens.length == 0)
	{
		auto currentSymbols = completionScope.getSymbolsInCursorScope(cursorPosition);
		foreach (s; currentSymbols.filter!(a => isPublicCompletionKind(a.kind)
				&& toUpper(a.name.data).startsWith(toUpper(partial))
				&& !response.completions.canFind!((r) {
					// this filters out similar symbols
					// fast check first, only compare full definition if it matches
					bool same = (r.identifier == a.name && r.kind == a.kind);
					if (same) {
						auto info = makeSymbolCompletionInfo(a, a.kind);
						if (info.definition != r.definition) same = false;
					}
					return same;
				})
				&& mightBeRelevantInCompletionScope(a, completionScope)))
		{
			response.completions ~= makeSymbolCompletionInfo(s, s.kind);
		}
		response.completionType = CompletionType.identifiers;
		return;
	}
	// "Module Scope Operator" : filter module decls
	else if (tokens.length == 1 && tokens[0] == tok!".")
	{
		auto currentSymbols = completionScope.getSymbolsInCursorScope(cursorPosition);
		foreach (s; currentSymbols.filter!(a => isPublicCompletionKind(a.kind)
				// TODO: for now since "module.partial" is transformed into ".partial"
				// we cant put the imported symbols that should be in the list.
				&& a.kind != CompletionKind.importSymbol
				&& a.kind != CompletionKind.dummy
				&& a.symbolFile == "stdin"
				&& (partial !is null && toUpper(a.name.data).startsWith(toUpper(partial))
					|| partial is null)
				&& mightBeRelevantInCompletionScope(a, completionScope)))
		{
			response.completions ~= makeSymbolCompletionInfo(s, s.kind);
		}
		response.completionType = CompletionType.identifiers;
		return;
	}

	if (tokens.length == 0)
		return;

	DSymbol*[] symbols = getSymbolsByTokenChain(completionScope, tokens,
		cursorPosition, completionType);

	// If calltipHint is templateArguments we ensure that the symbol is also templated
	if (callTipHint == CalltipHint.templateArguments
		&& symbols.length >= 1
		&& symbols[0].qualifier != SymbolQualifier.templated)
	{
		return;
	}

	if (symbols.length == 0)
		return;

	if (completionType == CompletionType.identifiers)
	{
		while (symbols[0].qualifier == SymbolQualifier.func
				|| symbols[0].kind == CompletionKind.functionName
				|| symbols[0].kind == CompletionKind.importSymbol
				|| symbols[0].kind == CompletionKind.aliasName)
		{
			symbols = symbols[0].type is null || symbols[0].type is symbols[0] ? []
				: [symbols[0].type];
			if (symbols.length == 0)
				return;
		}
		addSymToResponse(symbols[0], response, partial, completionScope);
		response.completionType = CompletionType.identifiers;
	}
	else if (completionType == CompletionType.calltips)
	{
		enforce(callTipHint != CalltipHint.none, "Make sure to have a properly defined calltipHint!");
		//trace("Showing call tips for ", symbols[0].name, " of kind ", symbols[0].kind);
		if (symbols[0].kind != CompletionKind.functionName
			&& symbols[0].callTip is null)
		{
			if (symbols[0].kind == CompletionKind.aliasName)
			{
				if (symbols[0].type is null || symbols[0].type is symbols[0])
					return;
				symbols = [symbols[0].type];
			}
			if (symbols[0].kind == CompletionKind.variableName)
			{
				auto dumb = symbols[0].type;
				if (dumb !is null)
				{
					if (dumb.kind == CompletionKind.functionName)
					{
						symbols = [dumb];
						goto setCallTips;
					}
					if (callTipHint == CalltipHint.indexOperator)
					{
						auto index = dumb.getPartsByName(internString("opIndex"));
						if (index.length > 0)
						{
							symbols = index;
							goto setCallTips;
						}
					}
					auto call = dumb.getPartsByName(internString("opCall"));
					if (call.length > 0)
					{
						symbols = call;
						goto setCallTips;
					}
				}
			}
			if (symbols[0].kind == CompletionKind.structName
				|| symbols[0].kind == CompletionKind.className)
			{
				if (callTipHint == CalltipHint.templateArguments)
				{
					response.completionType = CompletionType.calltips;
					response.completions = [generateStructConstructorCalltip(symbols[0], callTipHint)];
					return;
				}

				//Else we do calltip for regular arguments
				auto constructor = symbols[0].getPartsByName(CONSTRUCTOR_SYMBOL_NAME);
				if (constructor.length == 0)
				{
					// Build a call tip out of the struct fields
					if (symbols[0].kind == CompletionKind.structName)
					{
						response.completionType = CompletionType.calltips;
						response.completions = [generateStructConstructorCalltip(symbols[0], callTipHint)];
						return;
					}
				}
				else
				{
					symbols = constructor;
					goto setCallTips;
				}
			}
		}
	setCallTips:
		response.completionType = CompletionType.calltips;
		foreach (symbol; symbols)
		{
			if (symbol.kind != CompletionKind.aliasName && symbol.callTip !is null)
			{
				auto completion = makeSymbolCompletionInfo(symbol, char.init);
				// TODO: put return type
				response.completions ~= completion;
			}
		}
	}
}

bool mightBeRelevantInCompletionScope(const DSymbol* symbol, Scope* scope_)
{
	import dparse.lexer : tok;

	if (symbol.protection == tok!"private" &&
		!scope_.hasSymbolRecursive(symbol))
	{
		// scope is the scope of the current file so if the symbol is not in there, it's not accessible
		return false;
	}

	return true;
}


AutocompleteResponse.Completion generateStructConstructorCalltip(
	const DSymbol* symbol,
	CalltipHint calltipHint = CalltipHint.regularArguments
)
in
{
	if (calltipHint == CalltipHint.regularArguments)
	{
		assert(symbol.kind == CompletionKind.structName);
	}
}
do
{
	string generatedStructConstructorCalltip = calltipHint == CalltipHint.regularArguments ? "this(" : symbol.name ~ "!(";
	auto completionKindFilter = calltipHint == CalltipHint.regularArguments ? CompletionKind.variableName : CompletionKind.typeTmpParam;
	const(DSymbol)*[] fields =
	symbol.opSlice().filter!(a => a.kind == completionKindFilter).map!(a => cast(const(DSymbol)*) a).array();
	// Only instance fields make up the implicit constructor's parameters.
	// static, __gshared, and enum members have no per-instance storage,
	// so they are excluded from the generated call tip.
	if (calltipHint == CalltipHint.regularArguments)
		fields = fields.filter!(a => a.isAggregateField).array();
	fields.sort!((a, b) => a.location < b.location);
	foreach (i, field; fields)
	{
		if (field.kind != completionKindFilter)
			continue;
		i++;
		if (field.type !is null && calltipHint == CalltipHint.regularArguments)
		{
			generatedStructConstructorCalltip ~= field.type.name;
			generatedStructConstructorCalltip ~= " ";
		}
		generatedStructConstructorCalltip ~= field.name;
		if (i < fields.length)
			generatedStructConstructorCalltip ~= ", ";
	}
	generatedStructConstructorCalltip ~= ")";
	auto completion = makeSymbolCompletionInfo(symbol, char.init);
	completion.identifier = calltipHint == CalltipHint.regularArguments ? "this" : symbol.name;
	completion.definition = generatedStructConstructorCalltip;
	completion.typeOf = symbol.name;
	return completion;
}
