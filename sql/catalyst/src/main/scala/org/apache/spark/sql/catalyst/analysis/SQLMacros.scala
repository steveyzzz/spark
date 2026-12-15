/*
 * Licensed to the Apache Software Foundation (ASF) under one or more
 * contributor license agreements.  See the NOTICE file distributed with
 * this work for additional information regarding copyright ownership.
 * The ASF licenses this file to You under the Apache License, Version 2.0
 * (the "License"); you may not use this file except in compliance with
 * the License.  You may obtain a copy of the License at
 *
 *    http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package org.apache.spark.sql.catalyst.analysis

import java.util.Locale

import scala.collection.mutable

import org.apache.spark.sql.catalyst.FunctionIdentifier
import org.apache.spark.sql.catalyst.catalog.SQLFunction
import org.apache.spark.sql.catalyst.expressions.{Expression, SubqueryExpression}
import org.apache.spark.sql.catalyst.plans.logical.{DeleteFromTable, LogicalPlan, MergeIntoTable, UpdateTable}
import org.apache.spark.sql.catalyst.trees.TreePattern.{COMMAND, SQL_SCALAR_FUNCTION}
import org.apache.spark.sql.internal.SQLConf
import org.apache.spark.sql.types.{Metadata, MetadataBuilder}

/**
 * SQL macros: a SQL macro is a SQL function whose body can read columns of the query that calls
 * it. The body names such a column with an optional reference (`name?`, see
 * [[OptionalReferences]]) and declares no parameter for it.
 *
 * {{{
 *   CREATE MACRO not_health_check() RETURNS BOOLEAN
 *     RETURN NOT coalesce(uri? IN ('/healthz', '/ping'), false);
 *   -- `web_logs` has a column `uri`, and `firewall_logs` does not:
 *   SELECT * FROM web_logs WHERE not_health_check();       -- reads web_logs.uri
 *   SELECT * FROM firewall_logs WHERE not_health_check();  -- `uri?` is NULL
 *   SELECT * FROM waf_logs WHERE not_health_check(uri => request_path);
 * }}}
 *
 * An unqualified optional reference of the body that matches nothing in the body, i.e. neither a
 * parameter nor a column of a query of the body, is a caller reference of the macro. A call
 * means what it would mean if the caller had passed each caller reference as an argument:
 * `not_health_check()` reads the calling query exactly like `f(uri?)`. To that end,
 * `Analyzer.ResolveFunctions` lifts the caller references of the body to the call, as additional
 * inputs of the [[SQLFunctionExpression]]: the same optional references, unresolved, which the
 * rules of the calling query then resolve like any other optional reference of that query. A
 * named argument of the call that names a caller reference is that input instead. When the
 * analyzer expands the call, `ResolveOptionalReferences` binds the caller references of the body
 * to these inputs. Every other name of the body resolves as in a SQL function, and never against
 * the calling query.
 *
 * Unlike a SQL function, a macro resolves the unqualified names of the tables and functions of
 * its body on the SQL path of the query that calls it, not on a path that it stored when it was
 * created.
 */
object SQLMacros {

  /** Marks the alias of an input of a macro call that holds a caller reference of the macro. */
  val CALLER_REFERENCE_INPUT_METADATA_KEY: String = "__sqlMacroCallerReference"

  lazy val callerReferenceInputMetadata: Metadata =
    new MetadataBuilder().putBoolean(CALLER_REFERENCE_INPUT_METADATA_KEY, true).build()

  /**
   * The name of the input of a macro call that holds the caller reference `name`. An identifier
   * of the body can only match it if it is quoted, so a name of the body without `?` does not
   * resolve to it.
   */
  def callerReferenceInputName(name: String): String = name + "?"

  /** Returns `name` as the analysis compares names: as is if it is case sensitive. */
  def normalize(name: String): String =
    if (SQLConf.get.caseSensitiveAnalysis) name else name.toLowerCase(Locale.ROOT)

  /**
   * Handles `reference`, an optional reference that matches nothing where it is, if it is a caller
   * reference of the macro whose body is under analysis, see `AnalysisContext.sqlMacroBody`:
   * records it if the analysis collects the caller references of the body, and returns the
   * reference to the input of the macro call that holds it, if there is one. Returns None for a
   * reference that is NULL: one outside of the body of a macro, one with a qualifier, and one
   * whose input the analysis does not have because it only collects the caller references.
   */
  def resolveCallerReference(reference: UnresolvedAttribute): Option[Expression] = {
    AnalysisContext.get.sqlMacroBody.filter(_ => reference.nameParts.length == 1).flatMap { body =>
      val name = reference.nameParts.head
      val key = normalize(name)
      body.collectedCallerReferences.foreach(_.getOrElseUpdate(key, name))
      body.callerReferenceInputs.get(key).map(input => UnresolvedAttribute(Seq(input)))
    }
  }

  /**
   * Returns the name of the statement of `plan` that modifies existing rows, if any. Like an
   * optional reference, a macro that reads the query that calls it is not supported there: a
   * missing column must not change which rows the statement modifies.
   */
  def rowModifyingStatement(plan: LogicalPlan): Option[String] = {
    if (plan.containsPattern(COMMAND)) {
      plan.collectFirst {
        case _: DeleteFromTable => "DELETE"
        case _: UpdateTable => "UPDATE"
        case _: MergeIntoTable => "MERGE"
      }
    } else {
      None
    }
  }

  /**
   * Returns the first macro that the analyzed plan `plan` calls, including in the plans of its
   * subquery expressions, or None.
   */
  def findMacroCall(plan: LogicalPlan): Option[SQLFunction] = {
    def inExpression(expression: Expression): Iterator[SQLFunction] = {
      if (expression.containsPattern(SQL_SCALAR_FUNCTION) ||
          SubqueryExpression.hasSubquery(expression)) {
        expression.collect {
          case function: SQLScalarFunction if function.function.isMacro => Some(function.function)
          case subquery: SubqueryExpression => findMacroCall(subquery.plan)
        }.iterator.flatten
      } else {
        Iterator.empty
      }
    }
    plan.collect { case operator => operator }.iterator
      .flatMap(_.expressions)
      .flatMap(inExpression)
      .nextOption()
  }
}

/**
 * The state of the analysis of the body of a SQL macro, see [[SQLMacros]].
 *
 * @param path The macros whose bodies the analysis is in, from the outermost call to the macro of
 *             this body, to detect a cycle between macros: unlike SQL functions, macros bind the
 *             functions of their bodies when they are called.
 * @param callerReferenceInputs The names of the inputs of the macro call that hold the caller
 *                              references of the body, by the normalized name of the reference.
 * @param collectedCallerReferences If defined, the analysis collects the caller references of the
 *                                  body in it, by normalized name, in the order in which it finds
 *                                  them.
 */
case class SQLMacroBody(
    path: Seq[FunctionIdentifier],
    callerReferenceInputs: Map[String, String] = Map.empty,
    collectedCallerReferences: Option[mutable.LinkedHashMap[String, String]] = None)
